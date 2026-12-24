require_relative "errors"
require_relative "driver"

module Ios
  module Simulator
    # Translates one runtime_input event into driver calls, one subclass per
    # event type (the browser provider's RuntimeInputEvent shape). Runs on the
    # worker, beside the device, because coordinates and refs resolve against the
    # live screen.
    #
    # Coordinates are POINTS unless `space` says otherwise:
    #   { "type": "tap", "x": 120, "y": 340 }                    points
    #   { "type": "tap", "x": 240, "y": 680, "space": "pixels" } screenshot pixels
    #   { "type": "tap", "normalized_x": 0.5, "normalized_y": 0.9 }
    #   { "type": "tap", "ref": "s1e7" }                           center of an inspected element
    # Out-of-range coordinates are clamped to the screen and reported as
    # `clamped: true`; non-numeric or non-finite ones are rejected.
    class InputEvent
      # What an event needs from the live screen: its geometry and ref lookup.
      Surface = Struct.new(:screen, :frames, keyword_init: true) do
        def frame_for(ref, token) = frames.call(ref, token)
      end

      MAX_TEXT = 2_000
      SPACES = %w[points pixels normalized].freeze

      class << self
        def for(event)
          raise InvalidInputEvent.new("event must be an object") unless event.is_a?(Hash)

          event = event.transform_keys(&:to_s)
          name = event["type"].to_s.strip.downcase
          raise InvalidInputEvent.new("event.type is required") if name.empty?

          types.fetch(name) do
            raise UnsupportedInputEvent.new("unsupported input event #{name.inspect}; expected one of #{types.keys.sort.join(', ')}", type: name)
          end.new(event, name)
        end

        def types
          { "tap" => Tap, "click" => Tap, "touch" => Tap, "long_press" => LongPress, "longpress" => LongPress,
            "swipe" => Swipe, "scroll" => Scroll, "type" => Text, "text" => Text,
            "key" => Key, "button" => Key }
        end
      end

      attr_reader :name

      def initialize(event, name)
        @event = event
        @name = name
      end

      # Whether delivery needs the live screen (geometry, refs).
      def needs_surface? = true

      def deliver(_driver, _udid, _surface) = raise(NotImplementedError)

      private

      attr_reader :event

      def number(value, field)
        raise InvalidInputEvent.new("#{field} is required", field: field) if value.nil? || value.to_s.strip.empty?

        float = Float(value, exception: false)
        raise InvalidInputEvent.new("#{field} must be a finite number, got #{value.inspect}", field: field) unless float&.finite?

        float
      end

      def space
        value = (event["space"].presence || "points").to_s.downcase
        raise InvalidInputEvent.new("space must be one of #{SPACES.join(', ')}", field: "space") unless SPACES.include?(value)

        value
      end

      # A point from +spec+ (the event itself, or a swipe's from/to object).
      # => [x, y, clamped]
      def point(spec, surface, field: "event")
        spec = spec.transform_keys(&:to_s) if spec.is_a?(Hash)
        raise InvalidInputEvent.new("#{field} must be an object with ref, x/y or normalized_x/normalized_y", field: field) unless spec.is_a?(Hash)

        screen = surface.screen
        if spec["ref"].present?
          frame = surface.frame_for(spec["ref"].to_s, event["snapshot"].presence || event["snapshot_token"].presence)
          return screen.clamp(frame[:x] + frame[:width] / 2.0, frame[:y] + frame[:height] / 2.0)
        end

        if spec.key?("normalized_x") || spec.key?("normalized_y")
          return screen.from_normalized(number(spec["normalized_x"], "#{field}.normalized_x"), number(spec["normalized_y"], "#{field}.normalized_y"))
        end

        x = number(spec["x"], "#{field}.x")
        y = number(spec["y"], "#{field}.y")
        case space
        when "pixels" then screen.from_pixels(x, y)
        when "normalized" then screen.from_normalized(x, y)
        else screen.clamp(x, y)
        end
      end

      def duration(default, range)
        value = event["duration"] || event["duration_ms"]&.then { |ms| number(ms, "duration_ms") / 1000.0 }
        return default if value.nil?

        number(value, "duration").clamp(range.min, range.max)
      end

      def result(action, **fields) = { "action" => action }.merge(fields.transform_keys(&:to_s))
      def xy(x, y) = { "x" => x, "y" => y }

      class Tap < InputEvent
        def deliver(driver, udid, surface)
          x, y, clamped = point(event, surface)
          driver.tap(udid, x, y)
          result("tap", point: xy(x, y), clamped: clamped, ref: event["ref"].presence)
        end
      end

      # idb has no press-and-hold: a zero-length swipe held for `duration`.
      class LongPress < InputEvent
        def deliver(driver, udid, surface)
          x, y, clamped = point(event, surface)
          held = duration(1.0, 0.3..10.0)
          driver.swipe(udid, x, y, x, y, duration: held)
          result("long_press", point: xy(x, y), clamped: clamped, duration: held, ref: event["ref"].presence)
        end
      end

      class Swipe < InputEvent
        DIRECTIONS = {
          "up" => [ 0, -1 ], "down" => [ 0, 1 ], "left" => [ -1, 0 ], "right" => [ 1, 0 ]
        }.freeze

        def deliver(driver, udid, surface)
          from, to, clamped = endpoints(surface)
          held = duration(0.3, 0.05..5.0)
          driver.swipe(udid, from[0], from[1], to[0], to[1], duration: held)
          result(name, from: xy(*from), to: xy(*to), clamped: clamped, duration: held)
        end

        private

        # The direction the FINGER moves.
        def finger_direction = event["direction"]

        def endpoints(surface)
          if event["from"] || event["to"]
            fx, fy, fc = point(event["from"], surface, field: "from")
            tx, ty, tc = point(event["to"], surface, field: "to")
            return [ [ fx, fy ], [ tx, ty ], fc || tc ]
          end

          direction = finger_direction.to_s.downcase
          unless DIRECTIONS.key?(direction)
            raise InvalidInputEvent.new("#{name} needs from/to points or a direction (#{DIRECTIONS.keys.join(', ')})", field: "direction")
          end

          screen = surface.screen
          sx, sy, clamped = start_point(surface)
          dx, dy = DIRECTIONS.fetch(direction)
          travel = event["distance"].nil? ? (dx.zero? ? screen.height : screen.width) * 0.4 : number(event["distance"], "distance")
          raise InvalidInputEvent.new("distance must be positive", field: "distance") unless travel.positive?

          ex, ey, end_clamped = screen.clamp(sx + dx * travel, sy + dy * travel)
          [ [ sx, sy ], [ ex, ey ], clamped || end_clamped ]
        end

        def start_point(surface)
          start = event["start"] || (event["ref"] || event.key?("x") || event.key?("normalized_x") ? event : nil)
          return point(start, surface, field: "start") if start

          surface.screen.clamp(surface.screen.width / 2.0, surface.screen.height / 2.0)
        end
      end

      # `scroll` names the direction the CONTENT moves, as scrolling does:
      # scroll down reveals content below, so the finger moves up.
      class Scroll < Swipe
        INVERSE = { "up" => "down", "down" => "up", "left" => "right", "right" => "left" }.freeze

        private

        def finger_direction = INVERSE[event["direction"].to_s.downcase] || event["direction"]
      end

      class Text < InputEvent
        def needs_surface? = event["ref"].present?

        def deliver(driver, udid, surface)
          text = event["text"] || event["value"]
          raise InvalidInputEvent.new("text is required", field: "text") unless text.is_a?(String) && !text.empty?
          raise InvalidInputEvent.new("text is longer than #{MAX_TEXT} characters", field: "text") if text.length > MAX_TEXT

          focused = nil
          if event["ref"].present?
            x, y = point(event, surface)
            driver.tap(udid, x, y)
            focused = event["ref"]
          end
          driver.type_text(udid, text)
          result("type", length: text.length, ref: focused)
        end
      end

      # Hardware buttons, hardware-keyboard keys and the back gesture.
      class Key < InputEvent
        BUTTONS = {
          "home" => "HOME", "lock" => "LOCK", "power" => "LOCK", "sleep" => "LOCK", "side" => "SIDE_BUTTON",
          "side_button" => "SIDE_BUTTON", "siri" => "SIRI", "apple_pay" => "APPLE_PAY"
        }.freeze
        # USB HID usage codes for `idb ui key`.
        KEYS = {
          "enter" => 40, "return" => 40, "escape" => 41, "esc" => 41, "backspace" => 42, "delete" => 42, "tab" => 43,
          "space" => 44, "forward_delete" => 76, "right" => 79, "arrow_right" => 79, "arrowright" => 79, "left" => 80, "arrow_left" => 80, "arrowleft" => 80,
          "down" => 81, "arrow_down" => 81, "arrowdown" => 81, "up" => 82, "arrow_up" => 82, "arrowup" => 82
        }.freeze
        # Keyboard-page usage codes for the volume keys (HID 0x80/0x81/0x7F), sent
        # through `idb ui key`; idb has no volume button.
        VOLUME_KEYS = { "volume_up" => 128, "volume_down" => 129, "volume_mute" => 127, "mute" => 127 }.freeze

        def needs_surface? = key == "back"

        def deliver(driver, udid, surface)
          if BUTTONS.key?(key)
            driver.press_button(udid, BUTTONS.fetch(key))
            result("button", button: BUTTONS.fetch(key))
          elsif KEYS.key?(key)
            driver.press_key(udid, KEYS.fetch(key))
            result("key", key: key, key_code: KEYS.fetch(key))
          elsif key == "back"
            back(driver, udid, surface)
          elsif VOLUME_KEYS.key?(key)
            driver.press_key(udid, VOLUME_KEYS.fetch(key))
            result("key", key: key, key_code: VOLUME_KEYS.fetch(key))
          else
            raise InvalidInputEvent.new("unknown key or button #{key.inspect}; expected one of #{(BUTTONS.keys + KEYS.keys + VOLUME_KEYS.keys + %w[back]).sort.join(', ')}", field: "key")
          end
        end

        private

        def key
          raw = event["key"].presence || event["button"].presence || event["name"].presence
          raise InvalidInputEvent.new("#{name} events need a key/button name", field: "key") unless raw

          raw.to_s.strip.downcase.tr(" -", "__")
        end

        # iOS has no back button: the edge swipe from the left edge is its equivalent.
        def back(driver, udid, surface)
          screen = surface.screen
          y = screen.height / 2.0
          to_x = screen.width * 0.6
          driver.swipe(udid, 1, y, to_x, y, duration: 0.25)
          result("back", from: xy(1, y), to: xy(to_x, y))
        end
      end
    end
  end
end
