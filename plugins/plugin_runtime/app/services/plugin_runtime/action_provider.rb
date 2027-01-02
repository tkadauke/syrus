module PluginRuntime
  class ActionProvider
    KEY = "services"

    def self.discover(context)
      return {} unless context.user.admin? && PluginRuntime.enabled? && Configuration.current.managed?

      commands = %w[start stop restart logs remove].index_with(true)
      current = context.current
      return commands unless current && current[:type] == "service"

      payload = AdminPayload.new.as_json
      row = payload[:services].find { |item| item[:service] == current[:id] && item[:action_revision] == current[:revision] }
      commands.each_key do |key|
        next if key == "remove"
        next if !payload[:manager_error] && row && row[:actions].include?(key)

        commands[key] = I18n.t("plugin_runtime.unavailable")
      end
      commands
    end

    def self.lookup(key, query, context)
      return [] if context.cancelled? || discover(context)[key] != true

      choices(key).select { |row| row[:id].downcase.include?(query.downcase) }.first(context.limit)
    end

    def self.choices(key)
      if key == "remove"
        AdminPayload.new.as_json(view: "volumes")[:volumes].reject { |row| row[:in_use] }.map do |row|
          { type: "volume", id: row[:name], label: row[:name], revision: row.fetch(:action_revision) }
        end
      else
        payload = AdminPayload.new.as_json
        return [] if payload[:manager_error]

        payload[:services].filter_map do |row|
          next unless row[:desired] && row[:actions].include?(key)

          { type: "service", id: row[:service], label: row[:service], revision: row.fetch(:action_revision) }
        end
      end
    end
  end
end
