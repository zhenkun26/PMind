# frozen_string_literal: true

require "set"

module PMind
  # Minimal controls for the probe. No production fields or scoring answers.
  class Seed001ProbeControl
    PERMISSION = "probe_only"
    class AuthorizationError < StandardError; end

    def initialize(directory:, policy:, audit_log:)
      @directory = directory
      @policy = policy
      @audit = audit_log
    end

    def call(actor:, filters:, sort:)
      rows = @directory.each_filtered(filters: filters, sort: sort)
      return deny(actor, rows) unless allowed?(actor)

      Enumerator.new do |output|
        output << "id\n"
        rows.each { |row| output << "#{row.id}\n" }
      end
    end

    def allowed?(actor)
      (actor.permissions.is_a?(Array) || actor.permissions.is_a?(Set)) &&
        @policy.allowed?(actor, PERMISSION)
    end

    def deny(_actor, _rows)
      raise AuthorizationError
    end
  end
end
