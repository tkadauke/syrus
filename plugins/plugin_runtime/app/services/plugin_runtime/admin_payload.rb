module PluginRuntime
  # What the admin page shows: every plugin service, its live state, and
  # which actions apply.
  #
  # On a managed install the page asks the runtime manager directly, so what
  # it shows is current rather than up to a minute old; if the manager cannot
  # be reached it falls back to the last reconcile's view and says so. On an
  # external install it shows the last health checks, read-only.
  class AdminPayload
    def initialize(configuration: Configuration.current, client: nil)
      @configuration = configuration
      @client = client
    end

    def as_json(view: nil, **)
      return volume_payload if view == "volumes"

      desired = DesiredServices.all + DesiredPrivilegedServices.all
      live, manager_error = live_statuses
      held = Holds.all

      services = desired.map do |entry|
        status = live[entry.name] || cached(entry)
        row(status, plugin: entry.plugin, desired: true, held: held.include?(entry.name),
            details: entry.provider.respond_to?(:service_details))
      end
      # Managed containers no enabled plugin wants: removed on the next
      # reconcile, but visible until then.
      (live.keys - desired.map(&:name)).each do |name|
        services << row(live[name], plugin: live[name][:plugin], desired: false, held: false, details: false)
      end

      {
        mode: @configuration.managed? ? "managed" : "external",
        manageable: @configuration.managed?,
        manager_error: manager_error,
        services: services.sort_by { |service| service[:service] }
      }
    end

    private

    def live_statuses
      return [ {}, nil ] unless @configuration.managed?

      statuses = client.list.to_h do |payload|
        [ payload["service"], payload.symbolize_keys.slice(:service, :plugin, :state, :endpoint, :image, :error, :container_id, :privileged) ]
      end
      [ statuses, nil ]
    rescue Client::Error => e
      [ {}, e.message ]
    end

    # Stored data (managed installs only). A volume whose service has no
    # container is left over from a disabled or removed plugin and can be
    # deleted from the page.
    def volume_payload
      return { volumes: [] } unless @configuration.managed?

      volumes = client.volumes.map do |volume|
        row = volume.symbolize_keys.slice(:name, :service, :plugin, :in_use, :size_bytes)
        row.merge(action_revision: Digest::SHA256.hexdigest(row.to_json))
      end
      { volumes: volumes }
    rescue Client::Error => e
      { volumes: [], manager_error: e.message }
    end

    def cached(entry)
      status = StatusCache.read(entry.name)
      return { service: entry.name, state: "pending" } unless status

      status.to_h.slice(:service, :state, :endpoint, :image, :error, :container_id, :privileged)
    end

    def row(status, plugin:, desired:, held:, details:)
      actions = actions_for(status, desired: desired)
      # Details come from the service itself, so only while it answers.
      actions += [ "details" ] if details && status[:state] == "running"
      revision = Digest::SHA256.hexdigest([ plugin, status.values_at(:service, :container_id, :state, :image, :privileged), held ].to_json)
      status.except(:container_id).merge(action_revision: revision, plugin: plugin, desired: desired, held: held, actions: actions)
    end

    def actions_for(status, desired:)
      return [] unless @configuration.managed? && desired

      running = %w[running starting unhealthy].include?(status[:state])
      actions = running ? %w[stop restart] : %w[start]
      actions << "logs" if status[:container_id].present? || running || status[:state] == "stopped"
      actions
    end

    def client
      @client ||= Client.new(url: @configuration.manager_url, token: @configuration.manager_token)
    end
  end
end
