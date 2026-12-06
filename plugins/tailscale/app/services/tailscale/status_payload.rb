module Tailscale
  class StatusPayload
    def self.call
      new.call
    end

    def call
      status = RemoteStatus.call
      hostname = status&.dig("hostname").presence

      {
        daemon_running: status.present? && status["daemon_running"] == true,
        connected: status.present? && status["connected"] == true,
        hostname: hostname,
        tailscale_url: hostname ? "https://#{hostname}" : nil,
        auth_key_present: Syrus::Host::PluginSettings.for("tailscale").present?(:auth_key),
        allowed_host: hostname,
        allowed_host_configured: hostname.present? && host_allowed?(hostname)
      }
    end

    private

    # Rails copies config.hosts into its host authorization middleware when
    # the app boots, so the tailnet hostname must be listed before boot
    # (SYRUS_ALLOWED_HOSTS); editing config.hosts at runtime never took effect.
    # This reports whether the running app would accept the host: an empty
    # list means host authorization is off. Read-only -- it never edits the
    # list.
    def host_allowed?(hostname)
      hosts = Array(Rails.application.config.hosts)
      hosts.empty? || ActionDispatch::HostAuthorization::Permissions.new(hosts).allows?(hostname)
    end
  end
end
