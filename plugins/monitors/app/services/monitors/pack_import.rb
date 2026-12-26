module Monitors
  class PackImport
    Outcome = Data.define(:target, :modules, :monitors)
    Refused = Class.new(StandardError) do
      attr_reader :refusals
      def initialize(refusals) = (@refusals = refusals; super())
    end

    def initialize(rules: RuleService.new) = @rules = rules

    def call(pack:, target:, credentials:, actor: nil)
      prepared = pack.prepare(target:, credentials:)
      return Result.refused(prepared.refusals) unless prepared.ok?

      outcome = nil
      Target.transaction do
        created_target = unwrap!(@rules.create_target(prepared.value.fetch(:target)))
        modules = prepared.value.fetch(:modules).map { |attributes| unwrap!(@rules.create_shared_module(**attributes, actor:)) }
        monitors = prepared.value.fetch(:monitors).map do |attributes|
          unwrap!(@rules.create_monitor(**attributes, target: created_target, actor:)).monitor
        end
        outcome = Outcome.new(target: created_target, modules:, monitors:)
      end
      Result.ok(outcome)
    rescue Refused => error
      Result.refused(error.refusals)
    end

    private

    def unwrap!(result)
      raise Refused.new(result.refusals) unless result.ok?
      result.value
    end
  end
end
