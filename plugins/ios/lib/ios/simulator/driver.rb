require_relative "errors"

module Ios
  module Simulator
    # The one interface the ios runtime session provider talks to. The provider
    # never shells out; it only calls these methods.
    #
    # Keep this interface NARROW and tool-agnostic (no idb or simctl vocabulary,
    # no argv, no file paths other than the app bundle to install). `IdbSimctlDriver`
    # is the first implementation, and it depends on idb, which can break when a
    # new Xcode ships. An XCUITest-runner driver (a small host app driven over
    # XCTest) can be dropped in as another subclass implementing the same
    # methods without touching the provider: only add methods here when every
    # plausible driver can honor them, and signal the rare exception with
    # UnsupportedOperation rather than widening the signature.
    #
    # All methods take the device UDID first, are synchronous, and raise
    # subclasses of Ios::Simulator::Error.
    class Driver
      Device = Data.define(:udid, :name, :state, :runtime, :available) do
        def booted? = state == "Booted"
      end

      Frame = Data.define(:codec, :data, :sequence, :at)

      # Accessibility element. `frame` is { x:, y:, width:, height: } in points.
      UiElement = Data.define(:type, :label, :identifier, :value, :frame, :enabled, :role, :children)

      HARDWARE_BUTTONS = %w[HOME LOCK SIDE_BUTTON APPLE_PAY SIRI].freeze

      def list_devices = unsupported(__method__)
      def create_device(template, name:) = unsupported(__method__)
      def delete_device(udid) = unsupported(__method__)
      def boot(udid) = unsupported(__method__)
      def wait_booted(udid, timeout: 120) = unsupported(__method__)
      def shutdown(udid) = unsupported(__method__)
      def install(udid, app_path) = unsupported(__method__)
      def launch(udid, bundle_id, args: [], env: {}) = unsupported(__method__)
      def terminate(udid, bundle_id) = unsupported(__method__)
      # => PNG bytes (binary String)
      def screenshot(udid) = unsupported(__method__)
      # => Array<UiElement> (the accessibility tree)
      def describe_ui(udid) = unsupported(__method__)
      def tap(udid, x, y) = unsupported(__method__)
      def swipe(udid, from_x, from_y, to_x, to_y, duration: 0.3) = unsupported(__method__)
      def type_text(udid, text) = unsupported(__method__)
      def press_button(udid, button) = unsupported(__method__)
      # Hardware keyboard key by USB HID usage code (e.g. 40 = Return).
      def press_key(udid, key_code) = unsupported(__method__)
      # Yields Frame objects until the block stops consuming (break) or the
      # stream ends. Without a block returns an Enumerator. `scale` (0 < s < 1)
      # shrinks frames and `quality` (0..1) sets JPEG quality; nil keeps the
      # source's own size/quality.
      def video_stream(udid, codec: :mjpeg, fps: 15, scale: nil, quality: nil, &block) = unsupported(__method__)
      # => { lines: Array<String>, truncated: Boolean }
      def logs(udid, since: nil, limit_bytes: nil) = unsupported(__method__)

      private

      def unsupported(name)
        raise UnsupportedOperation.new("#{self.class.name} does not implement #{name}", operation: name.to_s)
      end
    end
  end
end
