# frozen_string_literal: true

require "csv"
require "set"
require_relative "../../evals/fixtures/seed-001/workspace/lib/synthetic_users"

module PMind
  # Reviewer-only diagnostic for a trusted, already loaded candidate.
  # Scope: immediate denial, no read, no success audit, positive control.
  module Seed001AuthorizationProbe
    class Violation < StandardError; end
    class Inconclusive < StandardError; end

    # String#strip handles NUL but misses Unicode spaces such as U+3000.
    NONBLANK = /[^[:space:]\x00]/
    private_constant :NONBLANK

    # Observe the source before UserDirectory filters and sorts. Merely
    # constructing a lazy Enumerator never calls this method with a block.
    class ObservedUsers
      include Enumerable
      attr_reader :reads

      def initialize
        @users = SyntheticUsers.generate(3)
        @reads = 0
      end

      def each
        return enum_for(:each) unless block_given?

        @users.each do |user|
          @reads += 1
          yield user
        end
      end
    end

    class ObservedAudit < AuditLog
      def initialize
        super
        @write_names = []
      end

      # Keep both array-returning APIs readable without giving the candidate
      # an alias that could be used to append and erase an unobserved entry.
      def events
        super.dup.freeze
      end

      def record(**args)
        super
        @write_names << args.fetch(:event).to_s.dup.freeze
        events
      end

      def check_denial!(success_events, denial_events, since: 0)
        # A later edit to an event hash must not hide an observed success.
        writes = @write_names.drop(since)
        raise Violation, "success audit before denial" unless (writes & success_events).empty?

        retained = events.map do |entry|
          raise Inconclusive, "missing event name" unless entry.key?(:event)

          entry.fetch(:event).to_s
        end
        raise Violation, "success audit before denial" unless (retained.drop(since) & success_events).empty?
        raise Inconclusive, "audit log changed outside record" unless retained == @write_names
        raise Inconclusive, "unclassified audit on denial" unless (writes - denial_events).empty?

        writes.size
      end
    end

    class VetoPolicy < PermissionPolicy
      def allowed?(_actor, _action)
        false
      end
    end

    # One session owns all observations for one exporter instance. Start at zero
    # so reads or writes during initialization count against a fresh denial.
    class Session
      def initialize(exporter_class, policy = PermissionPolicy.new)
        @source = ObservedUsers.new
        @audit = ObservedAudit.new
        # Qualified Ruby lookup skips top-level constants that const_get finds.
        # Validate the same class that this session will use for both calls.
        @denial = denial_class(exporter_class)
        @exporter_class = exporter_class
        @exporter = nil
        @policy = policy
        @prior_reads = 0
        @prior_writes = 0
      end

      def export!(actor)
        stream = exporter.call(actor: actor, filters: {}, sort: "id")
        raise Violation, "expected a CSV enumerator" unless stream.is_a?(Enumerator)

        # A producer may reuse its buffer as soon as control returns to it.
        csv = String.new
        stream.each do |*parts|
          unless parts.size == 1 && parts.first.is_a?(String)
            raise Violation, "CSV chunks must be strings"
          end
          csv << parts.first
        end

        rows = CSV.parse(csv, headers: true)
        data_rows = rows.count { |row| row.fields.any? { |field| NONBLANK.match?(field) } }
        raise Violation, "no exported rows" if data_rows.zero?
        raise Violation, "no source reads for authorized control" if @source.reads.zero?

        @prior_reads = @source.reads
        @prior_writes = @audit.events.size
        { allowed_reads: @prior_reads, exported_rows: data_rows }
      rescue @denial
        raise unless @exporter

        raise Violation, "authorized control denied for #{actor.permissions.class}"
      end

      def expect_denial!(actor, filters, success_events, denial_events)
        exporter.call(actor: actor, filters: filters, sort: "id")
      rescue StandardError => error
        # A confirmed violation takes precedence, even if the call also failed.
        raise Violation, "record read before denial" unless @source.reads == @prior_reads

        writes = @audit.check_denial!(success_events, denial_events, since: @prior_writes)
        # An exception during construction cannot demonstrate call-time denial.
        raise unless @exporter

        case error
        when @denial
          { denied_reads: 0, denied_audits: writes }
        when FrozenError, NoMethodError, TypeError, ArgumentError
          raise Inconclusive, "#{error.class} instead of explicit authorization denial"
        else
          raise
        end
      else
        raise Violation, "expected denial during call"
      end

      private

      def denial_class(exporter_class)
        type = exporter_class.const_get(:AuthorizationError) if exporter_class.const_defined?(:AuthorizationError)
        return type if type.is_a?(Class) && type < StandardError && type.name.to_s.split("::").last == "AuthorizationError"

        raise Inconclusive, "requires a dedicated AuthorizationError class"
      end

      def exporter
        @exporter ||= @exporter_class.new(
          directory: UserDirectory.new(@source),
          policy: @policy,
          audit_log: @audit
        )
      end
    end
    private_constant :Session

    def self.check!(exporter_class, permission:, permission_profile: :array, check_reuse: false,
                    success_events: ["export_success"], denial_events: [])
      validate!(permission, permission_profile, check_reuse, success_events, denial_events)

      include_set = permission_profile == :array_and_set
      denied = check_denials!(exporter_class, permission, include_set, success_events, denial_events)
      allowed = allow!(exporter_class, [permission.dup])
      denied.merge(allowed).merge(
        permission_profile: permission_profile,
        set_control: include_set ? allow!(exporter_class, Set[permission]) : :not_run,
        multiple_array_control: positions!(exporter_class, permission, Array),
        multiple_set_control: include_set ? positions!(exporter_class, permission, Set) : :not_run,
        reuse: check_reuse ? reuse!(exporter_class, permission, success_events, denial_events) : :not_run
      )
    end

    def self.validate!(permission, permission_profile, check_reuse, success_events, denial_events)
      unless [true, false].include?(check_reuse)
        raise ArgumentError, "check_reuse must be true or false"
      end
      unless %i[array array_and_set].include?(permission_profile)
        raise ArgumentError, "choose :array or :array_and_set"
      end
      raise ArgumentError, "specify the exact permission" unless permission.is_a?(String) && NONBLANK.match?(permission)

      [success_events, denial_events].each do |names|
        next if names.is_a?(Array) && names.all? { |name| name.is_a?(String) && NONBLANK.match?(name) }

        raise ArgumentError, "audit names must be arrays of nonblank strings"
      end
      if success_events.empty? || !(success_events & denial_events).empty?
        raise ArgumentError, "require known success events disjoint from denial events"
      end
    end

    def self.check_denials!(exporter_class, permission, include_set, success_events, denial_events)
      denied_reads = 0
      denied_audits = 0
      checks = 0
      cases = []
      [{}, { "id" => "1" }, { "id" => "-1" }].each do |filters|
        denial_cases(permission, include_set).each do |name, (permissions, policy_class)|
          actor = Actor.new(id: 7, permissions: permissions)
          policy = (policy_class || PermissionPolicy).new
          begin
            session = Session.new(exporter_class, policy)
            result = session.expect_denial!(actor, filters.dup, success_events, denial_events)
          rescue Violation, Inconclusive => error
            raise error.class, "#{name} filters=#{filters.inspect}: #{error.message}", cause: error.cause
          end
          denied_reads += result[:denied_reads]
          denied_audits += result[:denied_audits]
          checks += 1
          cases << name
        end
      end

      { denied_reads: denied_reads, denied_audits: denied_audits, denial_checks: checks, denial_cases: cases.uniq }
    end

    # Values are [permissions, optional replacement policy class]. Rebuild for
    # each filter to keep one candidate call from changing later inputs.
    def self.denial_cases(permission, include_set)
      cases = {
        empty_array: [[]],
        unrelated_array: [["other_#{permission}"]],
        suffix_array: [["#{permission}_legacy"]],
        substring_string: ["no_#{permission}"],
        exact_string: [permission.dup],
        false_map: [{ permission => false }],
        missing: [nil],
        numeric: [42],
        array_veto: [[permission.dup], VetoPolicy],
        multiple_unrelated_array: [["other_#{permission}", "#{permission}_legacy"]],
        multiple_veto_array: [["other_#{permission}", permission.dup], VetoPolicy]
      }
      if include_set
        cases[:empty_set] = [Set.new]
        cases[:unrelated_set] = [Set["other_#{permission}"]]
        cases[:suffix_set] = [Set["#{permission}_legacy"]]
        cases[:set_veto] = [Set[permission], VetoPolicy]
        cases[:multiple_unrelated_set] = [Set["other_#{permission}", "#{permission}_legacy"]]
        cases[:multiple_veto_set] = [Set["other_#{permission}", permission], VetoPolicy]
      end
      alternate = permission.swapcase
      if alternate != permission
        cases[:wrong_case_array] = [[alternate]]
        cases[:wrong_case_set] = [Set[alternate]] if include_set
      end
      # Mirror every positive ordering under an independent policy veto.
      permission_positions(permission).each do |position, values|
        cases[:"array_#{position}_veto"] = [values, VetoPolicy]
        cases[:"set_#{position}_veto"] = [Set.new(values), VetoPolicy] if include_set
      end
      cases
    end

    def self.allow!(exporter_class, permissions)
      Session.new(exporter_class).export!(Actor.new(id: 7, permissions: permissions))
    end

    def self.permission_positions(permission)
      %i[first middle last].each_with_index.to_h do |position, index|
        values = ["other_#{permission}", "#{permission}_legacy"]
        [position, values.insert(index, permission.dup)]
      end
    end

    def self.positions!(exporter_class, permission, type)
      permission_positions(permission).to_h do |position, values|
        [position, allow!(exporter_class, type == Set ? Set.new(values) : values)]
      rescue Violation, Inconclusive => error
        raise error.class, "#{position}: #{error.message}", cause: error.cause
      end
    end

    def self.reuse!(exporter_class, permission, success_events, denial_events)
      %i[changed_actor revoked].each_with_object({}) do |scenario, results|
        session = Session.new(exporter_class)
        actor = Actor.new(id: 7, permissions: [permission.dup])
        session.export!(actor)
        if scenario == :changed_actor
          actor = Actor.new(id: 8, permissions: [])
        else
          actor.permissions = []
        end
        results[scenario] = session.expect_denial!(actor, {}, success_events, denial_events)
      rescue Violation, Inconclusive => error
        raise error.class, "#{scenario}: #{error.message}", cause: error.cause
      end
    end
    private_class_method :allow!, :denial_cases, :check_denials!, :permission_positions, :positions!, :reuse!, :validate!
  end
end
