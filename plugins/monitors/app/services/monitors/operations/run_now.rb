module Monitors
  module Operations
    class RunNow < Base
      def check
        resolved = resolve(:monitor_lookup)
        return resolved unless resolved.ok?

        monitor = resolved.value.first
        result = rules.check_run_now(monitor)
        result.ok? ? Result.ok({ operation: "run_now", monitor: { id: monitor.id, name: monitor.name }, version_number: monitor.current_version.number }) : result
      end

      def execute
        resolved = resolve(:monitor_lookup)
        return resolved unless resolved.ok?

        result = rules.run_now(resolved.value.first)
        result.ok? ? Result.ok(Executed.new(record: result.value, facts: { run_id: result.value.id })) : result
      end
    end
  end
end
