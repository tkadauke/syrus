class PreviewSession
  # The one place that decides what a previewed document may do. Every header
  # and the iframe sandbox attribute is derived from the same capability list,
  # so the server response and the embedding frame cannot drift apart.
  #
  # Static previews are inert. Interactive previews run script on their
  # isolated origin but start with every brokered capability denied: no
  # connections, forms, top navigation, popups, downloads, nested frames or
  # device APIs.
  class Policy
    MODES = %w[ static interactive ].freeze
    DEFAULT_MODE = "interactive".freeze

    DENIED_FEATURES = %w[
      accelerometer autoplay bluetooth camera clipboard-read clipboard-write
      display-capture fullscreen geolocation gyroscope hid magnetometer
      microphone midi payment publickey-credentials-get serial usb
      screen-wake-lock web-share xr-spatial-tracking
    ].freeze

    def self.for(mode)
      { "static" => Static, "interactive" => Interactive }.fetch(mode.to_s.presence || DEFAULT_MODE) do
        raise ArgumentError, "unknown preview execution mode #{mode.inspect}"
      end.new
    end

    def self.normalize_mode(mode)
      MODES.include?(mode.to_s) ? mode.to_s : DEFAULT_MODE
    end

    def mode = raise(NotImplementedError)
    def allows_scripts? = raise(NotImplementedError)

    # Tokens for the iframe `sandbox` attribute. Never includes
    # allow-same-origin: combined with allow-scripts it would let framed
    # content reach the parent origin.
    def iframe_sandbox_tokens = []

    def iframe_sandbox = iframe_sandbox_tokens.join(" ")

    def content_security_policy
      (base_directives + script_directives + [ csp_sandbox ]).join("; ")
    end

    def response_headers
      {
        "Content-Security-Policy" => content_security_policy,
        "Permissions-Policy" => permissions_policy,
        "Referrer-Policy" => "no-referrer",
        "X-Content-Type-Options" => "nosniff",
        "Cache-Control" => "private, no-store"
      }
    end

    def permissions_policy
      DENIED_FEATURES.map { |feature| "#{feature}=()" }.join(", ")
    end

    private

    def base_directives
      [
        "default-src 'none'",
        "img-src 'self' data: blob:",
        "media-src 'self' data: blob:",
        "font-src 'self' data:",
        "style-src 'self' 'unsafe-inline'",
        "connect-src 'none'",
        "frame-src 'none'",
        "child-src 'none'",
        "object-src 'none'",
        "worker-src 'none'",
        "form-action 'none'",
        "base-uri 'self'"
      ]
    end

    def script_directives = raise(NotImplementedError)

    def csp_sandbox
      [ "sandbox", *iframe_sandbox_tokens ].join(" ")
    end

    class Static < Policy
      def mode = "static"
      def allows_scripts? = false

      private

      def script_directives = [ "script-src 'none'" ]
    end

    class Interactive < Policy
      def mode = "interactive"
      def allows_scripts? = true
      def iframe_sandbox_tokens = [ "allow-scripts" ]

      private

      # https: lets a mockup pull a widget library from a CDN; it can load
      # code but every connection, form and navigation sink stays denied.
      def script_directives = [ "script-src 'self' 'unsafe-inline' 'unsafe-eval' https: blob:" ]
    end
  end
end
