module PluginRuntime
  # Docker Compose: the runtime manager pulls, starts and removes services.
  class ManagedDriver
    def initialize(client:)
      @client = client
    end

    def mode = "managed"

    # Ensure every desired service (generic and privileged), then remove
    # managed services nobody wants any more -- which is what disabling a
    # plugin amounts to.
    #
    # If the manager cannot be reached, nothing is removed. Acting on a partial
    # view is how a monitoring blip turns into every plugin's container being
    # torn down; waiting a minute for the next tick costs nothing.
    #
    # A service an operator stopped (Holds) is not ensured -- that would start
    # it again -- only re-read, so its cached status stays current.
    #
    # The holds are read once, before ensuring. A Stop that lands in between
    # (hold, then stop) would be undone by the ensure that follows, and later
    # ticks only re-read a held service, so it would stay running. So each
    # ensure re-checks the hold afterwards and stops the service if it is now
    # held: whichever of the two stops last, the held service ends stopped.
    def reconcile(desired, privileged: [])
      all = desired + privileged
      Holds.prune!(all.map(&:name))
      held = Holds.all
      desired.each do |entry|
        StatusCache.write(held.include?(entry.name) ? read_one(entry) : unless_held_since(entry) { ensure_one(entry) })
      end
      privileged.each do |entry|
        StatusCache.write(held.include?(entry.name) ? read_one(entry) : unless_held_since(entry) { ensure_privileged_one(entry) })
      end
      remove_unwanted(all)
    rescue Client::Unavailable => e
      all.each do |entry|
        StatusCache.write(ServiceStatus.build(service: entry.name, plugin: entry.plugin, mode: mode,
                                              state: "unavailable", error: e.message))
      end
    end

    # Ensures one service right away and records its status -- what the admin
    # page's Start and Restart use instead of waiting for the next tick.
    def ensure_now(entry)
      StatusCache.write(privileged_entry?(entry) ? ensure_privileged_one(entry) : ensure_one(entry))
    end

    private

    def privileged_entry?(entry)
      entry.provider.respond_to?(:privileged_env)
    end

    def unless_held_since(entry)
      status = yield
      return status unless Holds.held?(entry.name)

      ServiceStatus.from_manager(@client.stop(entry.name), plugin: entry.plugin)
    rescue Client::Unavailable
      raise
    rescue Client::Error
      read_one(entry)
    end

    def read_one(entry)
      ServiceStatus.from_manager(@client.status(entry.name), plugin: entry.plugin)
    rescue Client::Unavailable
      raise
    rescue Client::ManagerError => e
      ServiceStatus.build(service: entry.name, plugin: entry.plugin, mode: mode, state: "error", error: e.message)
    rescue Client::Error => e
      ServiceStatus.build(service: entry.name, plugin: entry.plugin, mode: mode, state: "error", error: e.message)
    end

    def ensure_one(entry)
      spec = request_for(entry)
      ServiceStatus.from_manager(@client.ensure_service(entry.name, spec), plugin: entry.plugin)
    rescue Client::Refused => e
      ServiceStatus.build(service: entry.name, plugin: entry.plugin, mode: mode, state: "error",
                          error: "refused by the runtime manager: #{e.message}")
    rescue Client::ManagerError => e
      ServiceStatus.build(service: entry.name, plugin: entry.plugin, mode: mode, state: "error", error: e.message)
    rescue Client::Unavailable
      raise
    rescue StandardError => e
      # The contributor's service_spec raised. Report it on that service and
      # leave the others alone.
      ServiceStatus.build(service: entry.name, plugin: entry.plugin, mode: mode, state: "error",
                          error: "#{entry.plugin} could not build its service spec: #{e.class}: #{e.message}")
    end

    # Same shape as ensure_one, but for the privileged lane: the request body
    # is env only, built from the provider's privileged_env rather than a
    # full service_spec.
    def ensure_privileged_one(entry)
      env = entry.provider.privileged_env.to_h.transform_values(&:to_s)
      ServiceStatus.from_manager(@client.ensure_privileged_service(entry.name, env), plugin: entry.plugin)
    rescue Client::Refused => e
      ServiceStatus.build(service: entry.name, plugin: entry.plugin, mode: mode, state: "error",
                          error: "refused by the runtime manager: #{e.message}")
    rescue Client::ManagerError => e
      ServiceStatus.build(service: entry.name, plugin: entry.plugin, mode: mode, state: "error", error: e.message)
    rescue Client::Unavailable
      raise
    rescue StandardError => e
      ServiceStatus.build(service: entry.name, plugin: entry.plugin, mode: mode, state: "error",
                          error: "#{entry.plugin} could not build its privileged env: #{e.class}: #{e.message}")
    end

    def request_for(entry)
      spec = entry.provider.service_spec.deep_stringify_keys
      spec["env"] = spec["env"].to_h.transform_values(&:to_s) if spec.key?("env")
      spec.merge("plugin" => entry.plugin)
    end

    # A desired service whose spec failed to build is still desired: it is in
    # `desired` by name regardless, so a broken spec never tears down a working
    # container.
    def remove_unwanted(desired)
      wanted = desired.map(&:name).to_set
      @client.list.each do |status|
        name = status["service"]
        next if name.blank? || wanted.include?(name)

        @client.remove(name)
        StatusCache.delete(name)
      end
    rescue Client::ManagerError
      nil
    end
  end
end
