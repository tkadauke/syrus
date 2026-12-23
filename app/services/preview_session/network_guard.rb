require "uri"

class PreviewSession
  # Decides whether previewed content may be pointed at a destination at all,
  # before any grant or connection is considered. The rules are deliberately
  # absolute: no grant, however broad, can name the Syrus application, another
  # preview origin, localhost, a private/link-local/metadata address, or a
  # non-HTTP scheme.
  module NetworkGuard
    class Forbidden < StandardError
      attr_reader :code

      def initialize(code, message = nil)
        @code = code
        super(message || code.to_s)
      end
    end

    SCHEMES = %w[ http https ].freeze
    DEFAULT_PORTS = { "http" => 80, "https" => 443 }.freeze

    Destination = Struct.new(:uri, :addresses, keyword_init: true) do
      def origin = NetworkGuard.origin_of(uri)
    end

    module_function

    # Syntactic and host-name checks only (no DNS). Raises Forbidden.
    def parse!(url, app_hosts: self.app_hosts)
      uri = URI.parse(url.to_s.strip)
      raise Forbidden.new(:scheme_not_allowed) unless uri.is_a?(URI::HTTP) && SCHEMES.include?(uri.scheme)
      raise Forbidden.new(:invalid_host) if uri.host.blank?
      raise Forbidden.new(:credentials_in_url) if uri.userinfo.present?

      host = uri.host.downcase.chomp(".")
      raise Forbidden.new(:syrus_origin) if forbidden_app_host?(host, app_hosts)
      raise Forbidden.new(:forbidden_network) if forbidden_literal?(host)

      uri
    rescue URI::InvalidURIError
      raise Forbidden.new(:invalid_url)
    end

    # Full check including DNS: returns the vetted addresses a connection must
    # be pinned to.
    def resolve!(url, app_hosts: self.app_hosts)
      uri = parse!(url, app_hosts: app_hosts)
      addresses = SsrfGuard.safe_addresses(uri.hostname)
      raise Forbidden.new(:forbidden_network) if addresses.empty?

      Destination.new(uri: uri, addresses: addresses)
    end

    def origin_of(uri)
      port = uri.port == DEFAULT_PORTS[uri.scheme] ? "" : ":#{uri.port}"
      "#{uri.scheme}://#{uri.host.downcase.chomp('.')}#{port}"
    end

    def origin_for(url, app_hosts: self.app_hosts)
      origin_of(parse!(url, app_hosts: app_hosts))
    end

    # Hosts that are Syrus itself: the configured application host, anything
    # the host-authorization allow-list names, and the preview base domain
    # (every preview origin, including other sessions of the same panel).
    def app_hosts
      hosts = [ ENV["SYRUS_APP_HOST"], *ENV["SYRUS_ALLOWED_HOSTS"].to_s.split(",") ]
      hosts.filter_map { |host| host.to_s.strip.sub(%r{\Ahttps?://}, "").sub(%r{[:/].*\z}, "").downcase.presence }.uniq
    end

    # Names and IP literals that are forbidden without asking DNS, so a grant
    # can never be created for them. (Names that merely resolve somewhere
    # private are caught by resolve!, at connection time.)
    def forbidden_literal?(host)
      return true if SsrfGuard::BLOCKED_HOSTNAMES.include?(host) || host.end_with?(".localhost")

      literal = host.match?(/\A[0-9a-fx.:\[\]]+\z/i) && (host.match?(/\d/) || host.include?(":"))
      literal && SsrfGuard.safe_addresses(host.delete("[]")).empty?
    end

    def forbidden_app_host?(host, app_hosts)
      base = ENV.fetch("SYRUS_PREVIEW_BASE_DOMAIN", "lvh.me").downcase
      return true if host == base || host.end_with?(".#{base}")

      app_hosts.any? { |app_host| host == app_host || host.end_with?(".#{app_host}") }
    end
  end
end
