module Monitors
  module Operations
    # Runs an unsaved definition against its target. It saves no version, so
    # no card is offered; the definition must still be valid first.
    class DryRun < Base
      def check
        resolved = resolve(:target_lookup)
        return resolved unless resolved.ok?

        target = resolved.value.first
        validated = rules.validate_definition(params["definition"], target: target)
        validated.ok? ? Result.ok({ operation: "dry_run", target: { id: target.id, name: target.name } }) : validated
      end

      def execute
        resolved = resolve(:target_lookup)
        return resolved unless resolved.ok?

        result = rules.dry_run(params["definition"], target: resolved.value.first)
        result.ok? ? Result.ok(Executed.new(record: result.value, facts: { run_id: result.value.id })) : result
      end
    end
  end
end
