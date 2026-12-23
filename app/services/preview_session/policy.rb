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

    ASSET_ORIGIN = %r{\Ahttps?://[a-z0-9]([a-z0-9.\-]*[a-z0-9])?(:\d{1,5})?\z}

    DENIED_FEATURES = %w[
      accelerometer autoplay bluetooth camera clipboard-read clipboard-write
      display-capture fullscreen geolocation gyroscope hid magnetometer
      microphone midi payment publickey-credentials-get serial usb
      screen-wake-lock web-share xr-spatial-tracking
    ].freeze

    # devices: Permissions-Policy features a session was minted with a grant
    # for; asset_origins: external origins whose images, styles, fonts and
    # media were granted. Both only ever widen an interactive session, and
    # only by exactly what was granted: static mode ignores them.
    def self.for(mode, devices: [], asset_origins: [])
      { "static" => Static, "interactive" => Interactive }.fetch(mode.to_s.presence || DEFAULT_MODE) do
        raise ArgumentError, "unknown preview execution mode #{mode.inspect}"
      end.new(devices: devices, asset_origins: asset_origins)
    end

    attr_reader :devices, :asset_origins

    def initialize(devices: [], asset_origins: [])
      @devices = (Array(devices).map(&:to_s) & Capability::DEVICE_FEATURES).sort.freeze
      # Origins land verbatim in the CSP, so anything that is not a plain
      # scheme://host[:port] is dropped rather than escaped.
      @asset_origins = Array(asset_origins).map(&:to_s).grep(ASSET_ORIGIN).uniq.sort.freeze
    end

    def self.normalize_mode(mode)
      MODES.include?(mode.to_s) ? mode.to_s : DEFAULT_MODE
    end

    def mode = raise(NotImplementedError)
    def allows_scripts? = raise(NotImplementedError)
    # Whether the page may ask trusted chrome for authority (and so gets the
    # capability bootstrap). Static previews are silent: nothing is injected.
    def brokers_capabilities? = false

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

    # The sandboxed document has an opaque origin, so a granted feature has to
    # be allowed for `*` rather than `self`; the document embeds no frames
    # (frame-src 'none'), so nothing else can inherit it.
    def permissions_policy
      DENIED_FEATURES.map { |feature| devices.include?(feature) ? "#{feature}=*" : "#{feature}=()" }.join(", ")
    end

    # Value for the embedding iframe's `allow` attribute, the same grants the
    # response header carries.
    def iframe_allow = devices.map { |feature| "#{feature} *" }.join("; ")

    private

    def base_directives
      [
        "default-src 'none'",
        "img-src #{[ "'self' data: blob:", *asset_origins ].join(' ')}",
        "media-src #{[ "'self' data: blob:", *asset_origins ].join(' ')}",
        "font-src #{[ "'self' data:", *asset_origins ].join(' ')}",
        "style-src #{[ "'self' 'unsafe-inline'", *asset_origins ].join(' ')}",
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

      # Static previews never ask for anything, so nothing can widen them.
      def initialize(**) = super()

      private

      def script_directives = [ "script-src 'none'" ]
    end

    class Interactive < Policy
      def mode = "interactive"
      def allows_scripts? = true
      def brokers_capabilities? = true
      def iframe_sandbox_tokens = [ "allow-scripts" ]

      private

      # Scripts come only from the bound bundle (or inline/blob): a remote
      # script URL would be an arbitrary outbound channel for page data.
      def script_directives = [ "script-src 'self' 'unsafe-inline' 'unsafe-eval' blob:" ]
    end
  end
end
