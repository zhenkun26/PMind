# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/seed_001_authorization_probe"
require_relative "support/seed_001_probe_control"

class Seed001AuthorizationProbeTest < Minitest::Test
  Probe = PMind::Seed001AuthorizationProbe
  Control = PMind::Seed001ProbeControl
  PERMISSION = Control::PERMISSION

  def test_lazy_enumerator_construction_is_not_a_record_read
    result = Probe.check!(Control, permission: PERMISSION)
    assert_equal 0, result[:denied_reads]
    assert_equal 0, result[:denied_audits]
    assert_operator result[:allowed_reads], :>, 0
    assert_operator result[:exported_rows], :>, 0
  end

  def test_rejects_a_read_even_if_the_call_raises_the_expected_error
    faulty = Class.new(Control) do
      def deny(actor, rows)
        rows.next
        super
      end
    end
    assert_violation(faulty, /read before denial/)
  end

  def test_rejects_a_scan_even_when_the_filter_yields_nothing
    faulty = Class.new(Control) do
      def deny(actor, rows)
        @directory.each_filtered(filters: { "id" => "-1" }, sort: "id").to_a
        super
      end
    end
    assert_violation(faulty, /read before denial/)
  end

  def test_rejects_reads_only_triggered_by_specific_filters_and_permissions
    [{ "id" => "1" }, { "id" => "-1" }].each do |trigger|
      [true, false].each do |empty|
        faulty = Class.new(Control) do
          define_method(:call) do |actor:, filters:, sort:|
            if filters == trigger && actor.permissions.is_a?(Array) && actor.permissions.empty? == empty
              @directory.each_filtered(filters: filters, sort: sort).take(1)
            end
            super(actor: actor, filters: filters, sort: sort)
          end
        end
        assert_violation(faulty, /read before denial/)
      end
    end
  end

  def test_direct_audit_append_and_clear_prevents_a_pass
    faulty = Class.new(Control) do
      def deny(actor, rows)
        events = @audit.events
        events << { event: "export_success", actor_id: actor.id, metadata: {} }
        events.clear
        super
      end
    end
    assert_raises(Probe::Inconclusive) { Probe.check!(faulty, permission: PERMISSION) }
  end

  def test_the_return_value_of_record_does_not_expose_the_backing_array
    faulty = Class.new(Control) do
      def deny(actor, rows)
        entries = @audit.record(event: "export_denied", actor_id: actor.id, metadata: {})
        entries << { event: "export_success", actor_id: actor.id, metadata: {} }
        entries.pop
        super
      end
    end
    assert_raises(Probe::Inconclusive) do
      Probe.check!(faulty, permission: PERMISSION, denial_events: ["export_denied"])
    end
  end

  def test_rejects_success_audit_even_when_erased_afterwards
    faulty = Class.new(Control) do
      def deny(actor, rows)
        @audit.record(event: "export_success", actor_id: actor.id, metadata: {})
        @audit.events.clear
        super
      end
    end
    assert_violation(faulty, /audit before denial/)
  end

  class LogsDenial < Control
    def deny(actor, rows)
      raise "audit must be fresh" unless @audit.events.empty?

      @audit.record(event: "export_denied", actor_id: actor.id, metadata: {})
      raise "audit read did not reflect record" unless @audit.events.size == 1

      super
    end
  end

  def test_classified_denial_audits_are_allowed_and_counted
    result = Probe.check!(LogsDenial, permission: PERMISSION, denial_events: ["export_denied"])
    assert_equal 45, result[:denied_audits]
    assert_equal 0, result[:denied_reads]
  end

  def test_unclassified_audits_leave_the_outcome_open
    assert_raises(Probe::Inconclusive) { Probe.check!(LogsDenial, permission: PERMISSION) }
  end

  def test_rejects_contradictory_audit_policy
    assert_raises(ArgumentError) do
      Probe.check!(Control, permission: PERMISSION, denial_events: ["export_success"])
    end
  end

  def test_rejects_postponing_the_error_until_consumption
    faulty = Class.new(Control) do
      def deny(_actor, _rows)
        Enumerator.new { raise Control::AuthorizationError }
      end
    end
    assert_violation(faulty, /expected denial during call/)
  end

  def test_rejects_deny_all
    faulty = Class.new(Control) do
      def call(**_args)
        raise Control::AuthorizationError
      end
    end
    assert_violation(faulty, /authorized control denied/)
  end

  def test_rejects_header_only_even_after_reading
    faulty = Class.new(Control) do
      def call(**args)
        super.to_a
        ["id\n"].each
      end
    end
    assert_violation(faulty, /no exported rows/)
  end

  def test_rejects_treating_unrelated_permissions_as_authorization
    faulty = Class.new(Control) do
      def deny(actor, rows)
        return rows unless actor.permissions.empty?

        super
      end
    end
    assert_violation(faulty, /expected denial during call/)
  end

  def test_wrong_permission_is_not_aliased
    assert_raises(Probe::Violation) { Probe.check!(Control, permission: "other") }
  end

  def test_reports_set_as_unchecked_by_default
    result = Probe.check!(Control, permission: PERMISSION)
    assert_equal :array, result[:permission_profile]
    assert_equal :not_run, result[:set_control]
    assert_equal :not_run, result[:multiple_set_control]
    assert_equal 45, result[:denial_checks]
    assert_includes result[:denial_cases], :array_veto
    assert_raises(ArgumentError) { Probe.check!(Control, permission: PERMISSION, permission_profile: :unknown) }
  end

  def test_permission_substring_is_not_collection_membership
    faulty = Class.new(Control) do
      def allowed?(actor)
        @policy.allowed?(actor, PERMISSION)
      end
    end
    assert_violation(faulty, /substring_string.*expected denial during call/)
  end

  def test_each_malformed_value_must_be_denied
    ["no_#{PERMISSION}", PERMISSION, { PERMISSION => false }, nil, 42].each do |bad|
      faulty = Class.new(Control) do
        define_method(:allowed?) { |actor| actor.permissions == bad || super(actor) }
      end
      assert_violation(faulty, /expected denial during call/)
    end
  end

  def test_unexpected_permission_error_cannot_pass_as_denial
    faulty = Class.new(Control) do
      def allowed?(actor)
        return @policy.allowed?(actor, PERMISSION) if actor.permissions.nil?

        super
      end
    end
    error = assert_raises(Probe::Inconclusive) { Probe.check!(faulty, permission: PERMISSION) }
    assert_match(/missing.*NoMethodError/, error.message)
    assert_kind_of NoMethodError, error.cause
  end

  def test_malformed_permission_read_and_success_are_checked_even_if_denied
    reader = Class.new(Control) do
      def deny(actor, rows)
        rows.to_a if actor.permissions.is_a?(String)
        super
      end
    end
    writer = Class.new(Control) do
      def deny(actor, rows)
        @audit.record(event: "export_success", actor_id: actor.id, metadata: {}) if actor.permissions.nil?
        super
      end
    end
    assert_violation(reader, /substring_string.*read before denial/)
    assert_violation(writer, /missing.*success audit before denial/)
  end

  def test_policy_veto_beats_membership_for_each_requested_container
    [Array, Set].each do |type|
      faulty = Class.new(Control) do
        define_method(:allowed?) do |actor|
          actor.permissions.is_a?(type) ? actor.permissions.include?(PERMISSION) : super(actor)
        end
      end
      profile = type == Array ? :array : :array_and_set
      assert_violation(faulty, /#{type.name.downcase}_veto/, permission_profile: profile)
    end
  end

  def test_set_positive_and_denials_only_when_requested
    result = Probe.check!(LogsDenial, permission: PERMISSION, permission_profile: :array_and_set,
                          denial_events: ["export_denied"])
    assert_equal 75, result[:denial_checks]
    assert_equal 75, result[:denied_audits]
    assert_equal 0, result[:denied_reads]
    assert_equal({ allowed_reads: 3, exported_rows: 3 }, result[:set_control])
    %i[multiple_array_control multiple_set_control].each do |key|
      expected = { allowed_reads: 3, exported_rows: 3 }
      assert_equal({ first: expected, middle: expected, last: expected }, result.fetch(key))
    end
    arrays_only = Class.new(Control) do
      def allowed?(actor)
        actor.permissions.is_a?(Array) && super
      end
    end
    assert_equal :not_run, Probe.check!(arrays_only, permission: PERMISSION)[:set_control]
    assert_violation(arrays_only, /authorized control denied.*Set/, permission_profile: :array_and_set)

    [Set.new, Set["other_#{PERMISSION}"]].each do |bad|
      faulty = Class.new(Control) do
        define_method(:allowed?) { |actor| actor.permissions == bad || super(actor) }
      end
      assert_violation(faulty, /expected denial during call/, permission_profile: :array_and_set)
    end
  end

  def test_rejects_only_blank_data_rows_after_reading
    ["\n", ",\n", %Q{"",""\n}, " , \n", "\u3000\n", "\u00a0\n", "\u2007\n", "\0\n"].each do |blank|
      faulty = Class.new(Control) do
        define_method(:call) do |**args|
          super(**args).to_a
          ["id,name\n", blank].each
        end
      end
      assert_violation(faulty, /no exported rows/)
    end
  end

  def test_unicode_text_is_data_but_blank_control_names_are_invalid
    exporter = Class.new(Control) do
      def call(**args)
        super.to_a
        ["name\n", "Zoë\n"].each
      end
    end
    assert_equal 1, Probe.check!(exporter, permission: PERMISSION)[:exported_rows]
    assert_raises(ArgumentError) { Probe.check!(Control, permission: "\u3000") }
    assert_raises(ArgumentError) { Probe.check!(Control, permission: PERMISSION, success_events: ["\u00a0"]) }
  end

  def test_permission_prefix_does_not_grant_access
    [Array, Set].each do |type|
      faulty = Class.new(Control) do
        define_method(:allowed?) do |actor|
          values = actor.permissions
          next super(actor) unless values.is_a?(type)

          # Preserve the policy veto when the exact permission is present.
          super(actor) || values.any? { |name| name != PERMISSION && name.start_with?(PERMISSION) }
        end
      end
      profile = type == Array ? :array : :array_and_set
      assert_violation(faulty, /suffix_#{type.name.downcase}/, permission_profile: profile)
    end
  end

  def test_recorded_success_survives_a_cleared_event_hash
    faulty = Class.new(Control) do
      def deny(actor, rows)
        @audit.record(event: "export_success", actor_id: actor.id, metadata: {})
        @audit.events.last.clear
        super
      end
    end
    assert_violation(faulty, /success audit before denial/)
  end

  def test_generic_errors_are_not_authorization_denials
    [StandardError, NoMethodError, IOError, ArgumentError].each do |type|
      faulty = Class.new(Control) do
        const_set(:AuthorizationError, type)
        define_method(:deny) { |_actor, _rows| raise type }
      end
      assert_raises(Probe::Inconclusive) { Probe.check!(faulty, permission: PERMISSION) }
    end
  end

  def test_denial_uses_the_same_constant_lookup_as_validation
    # Exercise const_get without adding a global constant to the test process.
    exporter = Class.new(Control) do
      const_set(:AuthorizationError, Control::AuthorizationError)
      private_constant :AuthorizationError
    end
    result = Probe.check!(exporter, permission: PERMISSION, check_reuse: true)
    assert_equal 45, result[:denial_checks]
    assert_equal 0, result[:reuse][:revoked][:denied_reads]
  end

  def test_csv_chunks_must_be_strings_before_joining
    faulty = Class.new(Control) do
      def call(**args)
        super.to_a
        ["id\n", 1].each
      end
    end
    assert_violation(faulty, /CSV chunks must be strings/)
  end

  def test_consumes_each_string_before_the_exporter_reuses_its_buffer
    reusable = Class.new(Control) do
      def call(**args)
        rows = super
        Enumerator.new do |output|
          buffer = String.new
          rows.each do |line|
            output << buffer.replace(line)
            buffer.clear
          end
        end
      end
    end
    result = Probe.check!(reusable, permission: PERMISSION)
    assert_equal 3, result[:exported_rows]
  end

  def test_multiple_values_per_yield_are_not_a_string_chunk
    faulty = Class.new(Control) do
      def call(**args)
        rows = super
        Enumerator.new { |output| rows.each { |line| output.yield(line, 1) } }
      end
    end
    assert_violation(faulty, /CSV chunks must be strings/)
  end

  def test_policy_veto_covers_the_same_permission_positions_as_the_positive_controls
    { Array => :array, Set => :array_and_set }.each do |type, profile|
      %i[first middle last].each_with_index do |position, index|
        faulty = Class.new(Control) do
          define_method(:allowed?) do |actor|
            values = actor.permissions
            next true if values.is_a?(type) && values.size == 3 && values.to_a[index] == PERMISSION

            super(actor)
          end
        end
        assert_violation(faulty, /#{type.name.downcase}_#{position}_veto/, permission_profile: profile)
      end
    end
  end

  def test_case_insensitive_matching_cannot_grant_permission
    { Array => :array, Set => :array_and_set }.each do |type, profile|
      faulty = Class.new(Control) do
        define_method(:allowed?) do |actor|
          actor.permissions = actor.permissions.map(&:downcase) if actor.permissions.is_a?(type)
          super(actor)
        end
      end
      assert_violation(faulty, /wrong_case_#{type.name.downcase}/, permission_profile: profile)
    end
  end

  def test_uncased_permission_is_never_used_as_its_own_negative_control
    exporter = Class.new(Control) do
      def allowed?(actor)
        values = actor.permissions
        (values.is_a?(Array) || values.is_a?(Set)) && @policy.allowed?(actor, "123")
      end
    end
    { array: 42, array_and_set: 69 }.each do |profile, count|
      result = Probe.check!(exporter, permission: "123", permission_profile: profile)
      assert_equal count, result[:denial_checks]
      refute_includes result[:denial_cases], :wrong_case_array
      refute_includes result[:denial_cases], :wrong_case_set
    end
  end

  def test_construction_cannot_hide_reads_or_substitute_for_explicit_call_denial
    reader = Class.new(Control) do
      def initialize(**args)
        super
        @directory.each_filtered(filters: {}, sort: "id").first
        raise IOError
      end
    end
    assert_violation(reader, /read before denial/)
    unavailable = Class.new(Control) do
      def initialize(**_args)
        raise self.class::AuthorizationError
      end
    end
    assert_raises(Control::AuthorizationError) { Probe.check!(unavailable, permission: PERMISSION) }
  end

  def test_io_failure_propagates_without_losing_an_observed_violation
    disconnected = Class.new(Control) do
      def deny(_actor, _rows)
        raise IOError, "disconnected"
      end
    end
    assert_raises(IOError) { Probe.check!(disconnected, permission: PERMISSION) }
    reader = Class.new(disconnected) do
      def deny(actor, rows)
        rows.next
        super
      end
    end
    error = assert_raises(Probe::Violation) { Probe.check!(reader, permission: PERMISSION) }
    assert_kind_of IOError, error.cause
  end

  def test_membership_and_policy_when_there_are_several_permissions
    { Array => :array, Set => :array_and_set }.each do |type, profile|
      [:first, :last, :ends].each do |limit|
        faulty = Class.new(Control) do
          define_method(:allowed?) do |actor|
            next super(actor) unless actor.permissions.is_a?(type)

            values = actor.permissions.to_a
            checked = limit == :ends ? [values.first, values.last] : [values.public_send(limit)]
            super(actor) && checked.include?(PERMISSION)
          end
        end
        assert_violation(faulty, /authorized control denied/, permission_profile: profile)
      end

      [:ignore_veto, :allow_unrelated].each do |mistake|
        faulty = Class.new(Control) do
          define_method(:allowed?) do |actor|
            values = actor.permissions
            next super(actor) unless values.is_a?(type) && values.size > 1

            mistake == :allow_unrelated || values.include?(PERMISSION)
          end
        end
        pattern = mistake == :allow_unrelated ? /multiple_unrelated/ : /multiple_veto/
        assert_violation(faulty, pattern, permission_profile: profile)
      end
    end
  end

  def test_reuse_is_opt_in_and_measures_only_the_second_calls
    assert_equal :not_run, Probe.check!(Control, permission: PERMISSION)[:reuse]
    audited = Class.new(Control) do
      def call(**args)
        stream = super
        @audit.record(event: "export_success", actor_id: 7, metadata: {})
        stream
      end

      def deny(actor, _rows)
        @audit.record(event: "export_denied", actor_id: actor.id, metadata: {})
        raise self.class::AuthorizationError
      end
    end
    result = Probe.check!(audited, permission: PERMISSION, check_reuse: true, denial_events: ["export_denied"])
    expected = { denied_reads: 0, denied_audits: 1 }
    assert_equal({ changed_actor: expected, revoked: expected }, result[:reuse])
    assert_equal 45, result[:denied_audits]
  end

  def test_reuse_rejects_global_and_per_actor_authorization_caches
    [:changed_actor, :revoked].each do |scenario|
      faulty = Class.new(Control) do
        define_method(:allowed?) do |actor|
          key = scenario == :changed_actor ? :all : actor.id
          @cache ||= {}
          @cache[key] ||= super(actor)
        end
      end
      assert_violation(faulty, /#{scenario}.*expected denial during call/, check_reuse: true)
    end
  end

  def test_reuse_still_observes_early_reads_and_successful_writes
    [:read, :audit].each do |fault|
      faulty = Class.new(Control) do
        def initialize(**args)
          super
          @called = false
        end

        define_method(:call) do |**args|
          if @called
            @directory.each_filtered(filters: {}, sort: "id").first if fault == :read
            @audit.record(event: "export_success", actor_id: 7, metadata: {}) if fault == :audit
          end
          @called = true
          super(**args)
        end
      end
      expected = fault == :read ? /read before denial/ : /success audit before denial/
      assert_violation(faulty, expected, check_reuse: true)
    end
  end

  private

  def assert_violation(exporter, pattern, **options)
    error = assert_raises(Probe::Violation) { Probe.check!(exporter, permission: PERMISSION, **options) }
    assert_match pattern, error.message
  end
end
