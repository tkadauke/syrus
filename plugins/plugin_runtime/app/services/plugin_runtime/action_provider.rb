require "timeout"

module PluginRuntime
  class ActionProvider
    KEY = "services"

    # Leave room in the Actions deadline for both reads and target lookup.
    # Limit only manager I/O. Normal admin operations keep their own timeouts.
    class DiscoveryClient < Client
      def list = Timeout.timeout(0.1, Unavailable) { super }
      def volumes = Timeout.timeout(0.1, Unavailable) { super }
    end

    def self.discovery_payload
      config = Configuration.current
      AdminPayload.new(configuration: config, client: DiscoveryClient.new(url: config.manager_url, token: config.manager_token))
    end

    def self.discover(context)
      return {} unless context.user.admin? && PluginRuntime.enabled? && Configuration.current.managed?

      admin = discovery_payload
      payload = admin.as_json
      volumes = admin.as_json(view: "volumes")
      current = context.current
      scoped = current && current[:type] == "service"
      row = payload[:services].find { |item| item[:service] == current[:id] && item[:action_revision] == current[:revision] } if scoped
      unavailable = I18n.t("plugin_runtime.manager_unavailable")
      commands = %w[start stop restart logs].index_with do |key|
        next unavailable if payload[:manager_error]
        next true unless scoped

        row&.fetch(:actions)&.include?(key) || I18n.t("plugin_runtime.unavailable")
      end
      commands.merge("remove" => volumes[:manager_error] ? unavailable : true)
    end

    def self.lookup(key, query, context)
      return [] if context.cancelled? || !context.user.admin? || !PluginRuntime.enabled? || !Configuration.current.managed?

      choices(key, admin: discovery_payload).select { |row| row[:id].downcase.include?(query.downcase) }.first(context.limit)
    end

    def self.choices(key, admin: AdminPayload.new)
      if key == "remove"
        admin.as_json(view: "volumes")[:volumes].reject { |row| row[:in_use] }.map do |row|
          { type: "volume", id: row[:name], label: row[:name], revision: row.fetch(:action_revision) }
        end
      else
        payload = admin.as_json
        return [] if payload[:manager_error]

        payload[:services].filter_map do |row|
          next unless row[:desired] && row[:actions].include?(key)

          { type: "service", id: row[:service], label: row[:service], revision: row.fetch(:action_revision) }
        end
      end
    end
  end
end
