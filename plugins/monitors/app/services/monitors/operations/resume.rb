module Monitors
  module Operations
    class Resume < Base
      def check
        resolved = resolve(:monitor_lookup)
        return resolved unless resolved.ok?

        monitor = resolved.value.first
        result = step_id ? rules.check_set_step_enabled(monitor, step_id: step_id, enabled: true, actor: actor) : rules.check_set_monitor_enabled(monitor, enabled: true)
        return result unless result.ok?

        facts = step_id ? version_facts(result.value) : { held_for_approval: false, loosening: false }
        Result.ok({ operation: "resume", monitor: { id: monitor.id, name: monitor.name }, step_id: step_id }.merge(facts))
      end

      def execute
        resolved = resolve(:monitor_lookup)
        return resolved unless resolved.ok?

        monitor = resolved.value.first
        result = step_id ? rules.set_step_enabled(monitor, step_id: step_id, enabled: true, actor: actor) : rules.set_monitor_enabled(monitor, enabled: true)
        return result unless result.ok?

        Result.ok(Executed.new(record: monitor, facts: step_id ? version_facts(result.value) : {}))
      end
    end
  end
end
