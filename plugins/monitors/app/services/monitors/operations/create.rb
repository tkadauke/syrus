module Monitors
  module Operations
    class Create < Base
      def check
        resolved = resolve(:target_lookup, :settings_lookup)
        return resolved unless resolved.ok?

        target, settings = resolved.value
        result = rules.check_create_monitor(name: params["name"].to_s, target: target, definition: params["definition"], settings: settings, actor: actor)
        return result unless result.ok?

        Result.ok({ operation: "create", name: params["name"].to_s, target: { id: target.id, name: target.name } }.merge(version_facts(result.value)))
      end

      def execute
        resolved = resolve(:target_lookup, :settings_lookup)
        return resolved unless resolved.ok?

        target, settings = resolved.value
        result = rules.create_monitor(name: params["name"].to_s, target: target, definition: params["definition"], settings: settings, actor: actor)
        result.ok? ? Result.ok(Executed.new(record: result.value.monitor, facts: version_facts(result.value))) : result
      end
    end
  end
end
