class PreviewSession
  # The closed list of authority an interactive preview can ask for. Each kind
  # is a small class that knows how to normalise a request into its scope key
  # (what a grant is "for"), so grants for one destination or method never
  # stretch to another, and callers never branch on the kind.
  module Capability
    class Invalid < StandardError; end

    DURATIONS = %w[ once session always ].freeze

    class Base
      attr_reader :scope_key

      def self.kind = raise(NotImplementedError)

      def self.parse(_params) = new("*")

      def initialize(scope_key)
        @scope_key = scope_key.to_s.freeze
        freeze
      end

      def kind = self.class.kind
      # The Permissions-Policy feature a grant of this kind unlocks (device
      # kinds only); nil for everything the server or chrome performs itself.
      def device_feature = nil
      # The destination origin, for kinds scoped to one.
      def origin = nil

      def ==(other) = other.is_a?(Base) && kind == other.kind && scope_key == other.scope_key
      alias_method :eql?, :==
      def hash = [ kind, scope_key ].hash
      def to_h = { kind: kind, scope: scope_key }
    end

    class Unscoped < Base
      def self.parse(_params) = new("*")
    end

    class OriginScoped < Base
      def self.parse(params)
        new(NetworkGuard.origin_for(params[:url] || params["url"]))
      rescue NetworkGuard::Forbidden => e
        raise Invalid, e.code.to_s
      end

      def origin = scope_key
    end

    class MethodAndOrigin < Base
      METHODS = %w[ GET HEAD POST PUT PATCH DELETE ].freeze

      def self.parse(params)
        method = (params[:method] || params["method"] || "GET").to_s.upcase
        raise Invalid, "method_not_allowed" unless self::METHODS.include?(method)

        origin = NetworkGuard.origin_for(params[:url] || params["url"])
        new("#{method} #{origin}")
      rescue NetworkGuard::Forbidden => e
        raise Invalid, e.code.to_s
      end

      def http_method = scope_key.split(" ", 2).first
      def origin = scope_key.split(" ", 2).last
    end

    class Network < MethodAndOrigin
      def self.kind = "network"
    end

    class FormSubmit < MethodAndOrigin
      METHODS = %w[ GET POST ].freeze
      def self.kind = "form_submit"
    end

    class Navigate < OriginScoped
      def self.kind = "navigate"
    end

    # Letting a blocked HTML/CSS/image/font origin load. Not brokerable (the
    # browser loads it), so a grant widens the next session's CSP instead.
    class ExternalAsset < OriginScoped
      def self.kind = "external_asset"
    end

    class Download < Unscoped
      def self.kind = "download"
    end

    class ClipboardRead < Unscoped
      def self.kind = "clipboard_read"
    end

    class ClipboardWrite < Unscoped
      def self.kind = "clipboard_write"
    end

    class Camera < Unscoped
      def self.kind = "camera"
      def device_feature = "camera"
    end

    class Microphone < Unscoped
      def self.kind = "microphone"
      def device_feature = "microphone"
    end

    class Geolocation < Unscoped
      def self.kind = "geolocation"
      def device_feature = "geolocation"
    end

    ALL = [ Network, FormSubmit, Navigate, ExternalAsset, Download, ClipboardRead, ClipboardWrite, Camera, Microphone, Geolocation ].freeze
    REGISTRY = ALL.index_by(&:kind).freeze
    KINDS = REGISTRY.keys.freeze
    DEVICE_FEATURES = ALL.filter_map { |type| type.new("*").device_feature }.freeze

    def self.parse(kind, params = {})
      type = REGISTRY[kind.to_s] or raise Invalid, "unknown_capability"
      type.parse(params)
    end

    # Rebuilds a capability from its persisted kind and scope key.
    def self.from_scope(kind, scope_key)
      type = REGISTRY[kind.to_s] or raise Invalid, "unknown_capability"
      type.new(scope_key)
    end
  end
end
