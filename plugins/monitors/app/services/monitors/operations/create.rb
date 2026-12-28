module Monitors
  module Operations
    class Create < Base
      def check
        resolved = resolve(:target_lookup, :settings_lookup)
        return resolved unless resolved.ok?

        target, settings = resolved.value
        result = create_result(target, settings, check: true)
        return result unless result.ok?

        Result.ok({ operation: "create", name: params["name"].to_s, target: { id: target.id, name: target.name } }.merge(version_facts(result.value)))
      end

      def execute
        resolved = resolve(:target_lookup, :settings_lookup)
        return resolved unless resolved.ok?

        target, settings = resolved.value
        result = create_result(target, settings, check: false)
        result.ok? ? Result.ok(Executed.new(record: result.value.monitor, facts: version_facts(result.value))) : result
      end

      private

      def create_result(target, settings, check:)
        if params["template_id"]
          template = Template.find_by(id: params["template_id"])
          return Result.refused(Refusal.new(:template_unknown, path: [ "template_id" ], id: params["template_id"].to_s)) unless template
          method = check ? :check_create_monitor_from_template : :create_monitor_from_template
          rules.public_send(method, name: params["name"].to_s, target: target, template: template, variables: params["variables"] || {}, settings: settings, actor: actor)
        else
          method = check ? :check_create_monitor : :create_monitor
          rules.public_send(method, name: params["name"].to_s, target: target, definition: params["definition"], settings: settings, actor: actor)
        end
      end
    end
  end
end
