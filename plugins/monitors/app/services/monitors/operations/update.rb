module Monitors
  module Operations
    class Update < Base
      def check
        resolved = resolve(:monitor_lookup, :settings_lookup)
        return resolved unless resolved.ok?

        monitor, settings = resolved.value
        result = rules.check_update_monitor(monitor, definition: params["definition"], settings: settings, actor: actor)
        return result unless result.ok?

        Result.ok({ operation: "update", monitor: { id: monitor.id, name: monitor.name } }.merge(version_facts(result.value)))
      end

      def execute
        resolved = resolve(:monitor_lookup, :settings_lookup)
        return resolved unless resolved.ok?

        monitor, settings = resolved.value
        result = rules.update_monitor(monitor, definition: params["definition"], settings: settings, actor: actor)
        result.ok? ? Result.ok(Executed.new(record: monitor, facts: version_facts(result.value))) : result
      end
    end
  end
end
