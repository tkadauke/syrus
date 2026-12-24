require "json"
require "time"
require_relative "driver"

module Ios
  module Simulator
    # Defensive parsers for the real-world output shapes of simctl and idb.
    # Unknown keys are ignored, missing keys become nil, and a malformed entry is
    # skipped rather than failing the whole listing; only output that is not the
    # expected top-level shape at all raises InvalidOutput.
    module Parsers
      RUNTIME_PREFIX = "com.apple.CoreSimulator.SimRuntime.".freeze
      MAX_UI_DEPTH = 40

      module_function

      # `xcrun simctl list -j devices` => Array<Driver::Device>
      def simctl_devices(json)
        data = parse_json(json, "simctl list")
        groups = data.is_a?(Hash) ? data["devices"] : nil
        raise InvalidOutput.new("simctl list output has no devices object") unless groups.is_a?(Hash)

        groups.flat_map do |runtime_id, devices|
          next [] unless devices.is_a?(Array)

          devices.filter_map do |entry|
            next unless entry.is_a?(Hash) && entry["udid"].to_s != ""

            Driver::Device.new(
              udid: entry["udid"].to_s, name: entry["name"].to_s, state: entry["state"].to_s,
              runtime: runtime_name(runtime_id), available: available?(entry)
            )
          end
        end
      end

      # "com.apple.CoreSimulator.SimRuntime.iOS-17-5" => "iOS 17.5"
      def runtime_name(runtime_id)
        raw = runtime_id.to_s.delete_prefix(RUNTIME_PREFIX)
        platform, *version = raw.split("-")
        return raw if version.empty?

        "#{platform} #{version.join('.')}"
      end

      # Newer Xcode reports `isAvailable: true`; older reports
      # `availability: "(available)"` or "(unavailable, ...)".
      def available?(entry)
        return entry["isAvailable"] == true if entry.key?("isAvailable")
        return !entry["availability"].to_s.include?("unavailable") if entry.key?("availability")

        true
      end

      # `idb ui describe-all` => Array<Driver::UiElement>. Accepts a JSON array,
      # a single JSON object, or one JSON object per line (older idb).
      def idb_ui_elements(output)
        text = output.to_s.strip
        return [] if text.empty?

        items = begin
          parsed = JSON.parse(text)
          parsed.is_a?(Array) ? parsed : [ parsed ]
        rescue JSON::ParserError
          text.lines.map { |line| JSON.parse(line) }
        end
        items.filter_map { |item| ui_element(item, 0) }
      rescue JSON::ParserError => e
        raise InvalidOutput.new("idb describe-all output is not JSON: #{e.message[0, 120]}")
      end

      def ui_element(item, depth)
        return nil unless item.is_a?(Hash)

        children = depth < MAX_UI_DEPTH && item["children"].is_a?(Array) ? item["children"].filter_map { |c| ui_element(c, depth + 1) } : []
        Driver::UiElement.new(
          type: item["type"] || item["role_description"],
          label: item["AXLabel"] || item["label"],
          identifier: item["AXUniqueId"] || item["identifier"],
          value: item["AXValue"] || item["value"],
          frame: frame(item["frame"] || item["AXFrame"]),
          enabled: item.key?("enabled") ? item["enabled"] != false : true,
          role: item["role"],
          children: children
        )
      end

      # Accepts { "x":, "y":, "width":, "height": } or the AXFrame string
      # "{{0, 0}, {393, 852}}".
      def frame(raw)
        if raw.is_a?(Hash)
          values = %w[x y width height].map { |k| Float(raw[k], exception: false) }
          return nil if values.any?(&:nil?)

          return %i[x y width height].zip(values).to_h
        end
        numbers = raw.to_s.scan(/-?\d+(?:\.\d+)?/).map(&:to_f)
        return nil unless numbers.length == 4

        %i[x y width height].zip(numbers).to_h
      end

      # `simctl launch` prints "com.example.app: 12345".
      def launch_pid(output)
        output.to_s[/:\s*(\d+)\s*\z/, 1]&.to_i
      end

      def parse_json(text, what)
        JSON.parse(text.to_s)
      rescue JSON::ParserError => e
        raise InvalidOutput.new("#{what} output is not JSON: #{e.message[0, 120]}")
      end
    end
  end
end
