require "rails_helper"
require_relative "fakes"

# Geometry, ref freshness and event translation, against the recorded
# `idb ui describe-all` fixture and a fake driver. Nothing here touches idb.
RSpec.describe "iOS simulator input translation" do
  include IosSimulatorFakes

  let(:udid) { "AAAA-1111" }
  let(:elements) { IosSimulatorFakes.fixture_elements }
  # (Driver#tap is the touch method, so Object#tap is unavailable here.)
  let(:driver) do
    fake = IosSimulatorFakes::FakeDriver.new(devices: [ IosSimulatorFakes.device(udid, state: "Booted") ])
    fake.elements = elements
    fake
  end
  let(:handler) { Ios::Simulator::RelayHandler.new(driver: driver, runner: IosSimulatorFakes::FakeRunner.new, sleeper: ->(_) { }) }
  let(:context) { IosSimulatorFakes::FakeContext.new("77") }

  def inspect!(params = {}) = handler.call("inspect", { "simulator_udid" => udid }.merge(params), context)
  def input!(event) = handler.call("input", { "simulator_udid" => udid, "event" => event }, context)

  def error_for
    yield
    nil
  rescue Syrus::Host::RuntimeRelay::RemoteError => e
    e
  end

  def find_ref(tree, label)
    tree.each do |node|
      return node["ref"] if node["label"] == label

      found = find_ref(node["children"] || [], label)
      return found if found
    end
    nil
  end

  describe Ios::Simulator::Screen do
    def screen(points: [ 393, 852 ], scale: 3.0) = described_class.new(width: points[0].to_f, height: points[1].to_f, scale: scale, pixel_width: nil, pixel_height: nil)

    it "derives points from the application frame and the scale from the screenshot" do
      built = described_class.from_elements(elements, png: IosSimulatorFakes.png(1179, 2556))
      expect(built.to_h).to include("width" => 393.0, "height" => 852.0, "scale" => 3.0, "pixel_width" => 1179,
                                    "pixel_height" => 2556, "orientation" => "portrait", "unit" => "points")
    end

    it "reports landscape and a different scale for an iPad-like screen" do
      frame = { x: 0, y: 0, width: 1194, height: 834 }
      tree = [ Ios::Simulator::Driver::UiElement.new(type: "Application", label: "X", identifier: nil, value: nil, frame: frame, enabled: true, role: "AXApplication", children: []) ]
      built = described_class.from_elements(tree, png: IosSimulatorFakes.png(2388, 1668))
      expect(built.scale).to eq(2.0)
      expect(built.orientation).to eq("landscape")
    end

    it "falls back to the last known scale (then 1) when the screenshot is unreadable" do
      expect(described_class.from_elements(elements, scale: 2.0, png: "\x89PNG-fake".b).scale).to eq(2.0)
      expect(described_class.from_elements(elements).scale).to eq(1.0)
    end

    it "maps points, pixels and normalized coordinates, clamping to the screen" do
      s = screen
      expect(s.clamp(100, 200)).to eq([ 100.0, 200.0, false ])
      expect(s.clamp(-5, 9999)).to eq([ 0.0, 851.0, true ])
      expect(s.from_pixels(300, 600)).to eq([ 100.0, 200.0, false ])
      expect(s.from_normalized(0.5, 0.5)).to eq([ 196.5, 426.0, false ])
      expect(s.from_normalized(2, -1)).to eq([ 392.0, 0.0, true ])
    end

    it "rejects a tree with no frame to size the screen from" do
      expect { described_class.from_elements([]) }.to raise_error(Ios::Simulator::InvalidOutput)
    end
  end

  describe "inspect" do
    it "returns refs, element fields, screen geometry and a snapshot token" do
      driver.screenshot_bytes = IosSimulatorFakes.png(1179, 2556)
      result = inspect!
      expect(result).to include("snapshot_token" => a_string_starting_with("snapshot-"), "element_count" => 3, "truncated" => false)
      expect(result["screen"]).to include("width" => 393.0, "scale" => 3.0, "pixel_width" => 1179, "orientation" => "portrait")
      root = result["elements"].first
      expect(root).to include("ref" => "s1e1", "label" => "Settings", "visible" => true, "enabled" => true)
      search = result["elements"].drop(1).first
      expect(search).to include("ref" => "s1e2", "identifier" => "search", "value" => "wifi", "frame" => { "x" => 16.0, "y" => 120.0, "width" => 361.0, "height" => 44.0 })
      expect(result["elements"].last).to include("label" => "General", "enabled" => false)
    end

    it "marks off-screen elements invisible and bounds the element count" do
      many = (1..450).map { |i| Ios::Simulator::Driver::UiElement.new(type: "Cell", label: "c#{i}", identifier: nil, value: nil, frame: { x: 0, y: 900 + i, width: 10, height: 10 }, enabled: true, role: nil, children: []) }
      driver.elements = elements.first(1) + many
      result = inspect!
      expect(result["element_count"]).to eq(Ios::Simulator::Snapshots::MAX_ELEMENTS)
      expect(result["truncated"]).to be(true)
      expect(result["elements"][1]["visible"]).to be(false)
    end

    it "issues a new token on every inspect and invalidates the old refs" do
      first = inspect!
      ref = find_ref(first["elements"], "General")
      expect(inspect!["snapshot_token"]).not_to eq(first["snapshot_token"])
      error = error_for { input!({ "type" => "tap", "ref" => ref, "snapshot" => first["snapshot_token"] }) }
      expect(error.code).to eq("stale_ref")
    end
  end

  describe "ref freshness" do
    it "taps the center of a ref from the current snapshot" do
      ref = find_ref(inspect!["elements"], "Search")
      result = input!({ "type" => "tap", "ref" => ref })
      expect(driver.calls).to include([ :tap, udid, 196.5, 142.0 ])
      expect(result).to include("delivered" => true, "action" => "tap", "ref" => ref, "clamped" => false)
    end

    it "invalidates every ref once input has been delivered" do
      ref = find_ref(inspect!["elements"], "Search")
      input!({ "type" => "tap", "ref" => ref })
      expect(error_for { input!({ "type" => "tap", "ref" => ref }) }.code).to eq("stale_ref")
    end

    it "invalidates refs when the screen's structure changes under them" do
      ref = find_ref(inspect!["elements"], "Search")
      driver.elements = elements.first(2)
      expect(error_for { input!({ "type" => "tap", "ref" => ref }) }.code).to eq("stale_ref")
    end

    it "keeps refs valid when only a field's value changes" do
      ref = find_ref(inspect!["elements"], "Search")
      driver.elements = elements.map { |e| e.with(value: "changed") }
      expect(input!({ "type" => "tap", "ref" => ref })).to include("delivered" => true)
    end

    it "rejects a ref without any snapshot, an unknown ref, and a mismatched token" do
      expect(error_for { input!({ "type" => "tap", "ref" => "s1e1" }) }.code).to eq("stale_ref")
      snapshot = inspect!
      expect(error_for { input!({ "type" => "tap", "ref" => "s1e99" }) }.code).to eq("stale_ref")
      inspect!
      # A bare ref from the older snapshot must not alias the new snapshot's element.
      expect(error_for { input!({ "type" => "tap", "ref" => "s1e1" }) }.code).to eq("stale_ref")
      expect(error_for { input!({ "type" => "tap", "ref" => "s1e1", "snapshot" => snapshot["snapshot_token"] }) }.code).to eq("stale_ref")
    end

    it "never issues the same ref to concurrent records for one session" do
      snapshots = Ios::Simulator::Snapshots.new
      screen = Ios::Simulator::Screen.new(width: 393, height: 852, scale: 3.0, pixel_width: 1179, pixel_height: 2556)
      results = Queue.new
      callers = Array.new(8) do
        lambda do |barrier|
          barrier.wait(:record)
          results << snapshots.record(udid, elements, screen, now: 0.0)[1].pluck("ref")
        end
      end
      run_concurrent_writers(callers, timeout: 60, barrier_timeout: 60, checkout_connections: false)
      refs = callers.flat_map { results.pop(true) }
      expect(refs).not_to be_empty
      expect(refs).to eq(refs.uniq)
    end

    it "does not let an older inspect observation replace the screen read by input", :ci_only do
      snapshot = inspect!
      generation = snapshot["generation"]
      ref = find_ref(snapshot["elements"], "Search")
      inspect_result = nil
      input_error = nil
      captured = Queue.new
      updated = Queue.new
      # The screenshot follows the tree read. Hold just the first one while
      # input observes a newer screen, then let inspect retry normally.
      allow(driver).to receive(:screenshot).and_wrap_original do |original, *args|
        if driver.elements == elements
          captured << true
          updated.pop
        end
        original.call(*args)
      end
      callers = [
        ->(_) { inspect_result = inspect! },
        lambda do |_|
          captured.pop
          driver.elements = elements.first(2)
          input_error = error_for { input!({ "type" => "tap", "ref" => ref }) }
          updated << true
        end
      ]

      run_concurrent_writers(callers, timeout: 60, checkout_connections: false)

      expect(input_error).to have_attributes(code: "stale_ref")
      expect(driver.calls.map(&:first)).not_to include(:tap)
      expect(inspect_result["generation"]).to eq(generation + 1)
      expect(inspect_result["elements"].pluck("label")).to eq(driver.elements.map(&:label))
      expect(inspect_result["element_count"]).to eq(driver.elements.size)
    end

    def contend_during_capture
      allow(driver).to receive(:screenshot).and_wrap_original do |original, *args|
        # A point tap reads the current surface, superseding the pending tree.
        input!({ "type" => "tap", "x" => 10, "y" => 20 })
        yield if block_given?
        original.call(*args)
      end
    end

    it "bounds retries when concurrent observations keep replacing the inspect snapshot" do
      contend_during_capture
      error = Timeout.timeout(60) { error_for { inspect! } }

      expect(error).to have_attributes(code: "timeout")
      expect(driver.calls.count { |action, *| action == :tap }).to be_between(2, Ios::Simulator::RelayHandler::MAX_SNAPSHOT_RECORD_ATTEMPTS)
    end

    it "stops snapshot contention retries as soon as the relay call is cancelled" do
      contend_during_capture { context.cancelled = true }
      error = Timeout.timeout(60) { error_for { inspect! } }

      expect(error).to have_attributes(code: "timeout")
      expect(driver.calls.count { |action, *| action == :tap }).to eq(1)
    end

    it "invalidates refs even when delivery fails" do
      ref = find_ref(inspect!["elements"], "Search")
      allow(driver).to receive(:tap).and_raise(Ios::Simulator::DeviceNotBooted.new("down"))
      expect(error_for { input!({ "type" => "tap", "ref" => ref }) }.code).to eq("device_not_booted")
      allow(driver).to receive(:tap).and_call_original
      expect(error_for { input!({ "type" => "tap", "ref" => ref }) }.code).to eq("stale_ref")
    end
  end

  describe "tap / click / long_press" do
    it "taps points, treating click and touch as aliases" do
      %w[tap click touch].each do |type|
        expect { input!({ "type" => type, "x" => 100, "y" => "200.5" }) }
          .to change { driver.calls.count([ :tap, udid, 100.0, 200.5 ]) }.by(1)
      end
    end

    it "converts pixels with the device scale and normalized coordinates with the point size" do
      driver.screenshot_bytes = IosSimulatorFakes.png(1179, 2556)
      inspect! # learns scale 3
      input!({ "type" => "tap", "x" => 300, "y" => 600, "space" => "pixels" })
      input!({ "type" => "tap", "normalized_x" => 0.5, "normalized_y" => 1 })
      input!({ "type" => "tap", "x" => 0.25, "y" => 0.5, "space" => "normalized" })
      expect(driver.calls.select { |c| c[0] == :tap }.map { |c| c[2..] }).to eq([ [ 100.0, 200.0 ], [ 196.5, 851.0 ], [ 98.25, 426.0 ] ])
    end

    it "uses a landscape screen's own size for clamping" do
      frame = { x: 0, y: 0, width: 852, height: 393 }
      driver.elements = [ Ios::Simulator::Driver::UiElement.new(type: "Application", label: "X", identifier: nil, value: nil, frame: frame, enabled: true, role: nil, children: []) ]
      result = input!({ "type" => "tap", "x" => 5000, "y" => 5000 })
      expect(result).to include("clamped" => true)
      expect(driver.calls).to include([ :tap, udid, 851.0, 392.0 ])
    end

    it "clamps out-of-range points and reports it" do
      result = input!({ "type" => "tap", "x" => -10, "y" => 99_999 })
      expect(result).to include("clamped" => true, "point" => { "x" => 0.0, "y" => 851.0 })
    end

    it "performs a long press as a held zero-length swipe, clamping the duration" do
      input!({ "type" => "long_press", "x" => 50, "y" => 60, "duration" => 99 })
      input!({ "type" => "long_press", "x" => 50, "y" => 60 })
      expect(driver.calls.select { |c| c[0] == :swipe }).to eq([ [ :swipe, udid, 50.0, 60.0, 50.0, 60.0, 10.0 ], [ :swipe, udid, 50.0, 60.0, 50.0, 60.0, 1.0 ] ])
    end
  end

  describe "swipe / scroll" do
    it "swipes between explicit points in points or normalized space" do
      input!({ "type" => "swipe", "from" => { "x" => 200, "y" => 700 }, "to" => { "normalized_x" => 0.5, "normalized_y" => 0.2 } })
      expect(driver.calls).to include([ :swipe, udid, 200.0, 700.0, 196.5, 170.4, 0.3 ])
    end

    it "swipes by direction and distance from the center, in the finger's direction" do
      input!({ "type" => "swipe", "direction" => "up", "distance" => 300 })
      expect(driver.calls).to include([ :swipe, udid, 196.5, 426.0, 196.5, 126.0, 0.3 ])
    end

    it "scrolls in the content's direction, so the finger moves the other way" do
      input!({ "type" => "scroll", "direction" => "down" })
      from_y, to_y = driver.calls.reverse.assoc(:swipe).values_at(3, 5)
      expect(to_y).to be < from_y
      input!({ "type" => "scroll", "direction" => "left", "distance" => 100 })
      from_x, to_x = driver.calls.reverse.assoc(:swipe).values_at(2, 4)
      expect(to_x).to be > from_x
    end

    it "starts from a ref and clamps the end to the screen" do
      ref = find_ref(inspect!["elements"], "Search")
      input!({ "type" => "swipe", "direction" => "right", "ref" => ref, "distance" => 5000 })
      expect(driver.calls).to include([ :swipe, udid, 196.5, 142.0, 392.0, 142.0, 0.3 ])
    end

    it "rejects a swipe with neither points nor a valid direction, or a bad distance" do
      expect(error_for { input!({ "type" => "swipe" }) }.code).to eq("invalid_input_event")
      expect(error_for { input!({ "type" => "swipe", "direction" => "sideways" }) }.code).to eq("invalid_input_event")
      expect(error_for { input!({ "type" => "swipe", "direction" => "up", "distance" => -3 }) }.code).to eq("invalid_input_event")
      expect(error_for { input!({ "type" => "swipe", "from" => { "x" => 1, "y" => 1 } }) }.code).to eq("invalid_input_event")
    end
  end

  describe "type / text" do
    it "types text, never recording it in the result" do
      result = input!({ "type" => "text", "text" => "hello world" })
      expect(driver.calls).to include([ :type_text, udid, "hello world" ])
      expect(result).to include("length" => 11)
      expect(result.to_s).not_to include("hello")
    end

    it "taps a ref to focus it first" do
      ref = find_ref(inspect!["elements"], "Search")
      input!({ "type" => "type", "ref" => ref, "text" => "abc" })
      expect(driver.calls.map(&:first).select { |action| %i[tap type_text].include?(action) }).to eq(%i[tap type_text])
    end

    it "rejects missing, empty, non-string and oversized text" do
      [ {}, { "text" => "" }, { "text" => 5 }, { "text" => "a" * 2001 } ].each do |extra|
        expect(error_for { input!({ "type" => "type" }.merge(extra)) }.code).to eq("invalid_input_event")
      end
    end
  end

  describe "key / button" do
    it "presses hardware buttons by name" do
      input!({ "type" => "button", "button" => "home" })
      input!({ "type" => "key", "key" => "Lock" })
      input!({ "type" => "button", "button" => "side button" })
      expect(driver.calls.select { |c| c[0] == :press_button }.map(&:last)).to eq(%w[HOME LOCK SIDE_BUTTON])
    end

    it "sends hardware keyboard keys as HID usage codes" do
      input!({ "type" => "key", "key" => "Enter" })
      input!({ "type" => "key", "key" => "Backspace" })
      input!({ "type" => "key", "key" => "ArrowDown" })
      expect(driver.calls.select { |c| c[0] == :press_key }.map(&:last)).to eq([ 40, 42, 81 ])
    end

    it "treats back as the left-edge swipe" do
      input!({ "type" => "button", "button" => "back" })
      call = driver.calls.assoc(:swipe)
      expect(call.values_at(0, 2, 3, 5, 6)).to eq([ :swipe, 1, 426.0, 426.0, 0.25 ])
      expect(call[4]).to be_within(0.01).of(235.8)
    end

    it "sends volume keys as keyboard-page usage codes and rejects unknown keys" do
      { "volume_up" => 128, "volume_down" => 129, "mute" => 127 }.each do |name, code|
        input!({ "type" => "button", "button" => name })
        expect(driver.calls.reverse.assoc(:press_key)).to eq([ :press_key, udid, code ])
      end
      expect(error_for { input!({ "type" => "key", "key" => "banana" }) }.code).to eq("invalid_input_event")
      expect(error_for { input!({ "type" => "key" }) }.code).to eq("invalid_input_event")
    end
  end

  describe "malformed events" do
    it "rejects unknown event types with a structured error listing the supported ones" do
      error = error_for { input!({ "type" => "teleport" }) }
      expect(error.code).to eq("unsupported_input_event")
      expect(error.message).to include("tap", "swipe")
    end

    it "rejects non-objects, missing types and bad coordinates without touching the device" do
      expect(error_for { handler.call("input", { "simulator_udid" => udid, "event" => "tap" }, context) }.code).to eq("invalid_input_event")
      expect(error_for { input!({}) }.code).to eq("invalid_input_event")
      [ { "x" => "abc", "y" => 1 }, { "x" => 1 }, { "x" => Float::INFINITY, "y" => 1 }, { "x" => "NaN", "y" => 1 },
        { "normalized_x" => "z", "normalized_y" => 1 }, { "x" => 1, "y" => 1, "space" => "furlongs" } ].each do |coords|
        expect(error_for { input!({ "type" => "tap" }.merge(coords)) }.code).to eq("invalid_input_event")
      end
      expect(driver.calls.map(&:first)).not_to include(:tap, :swipe)
    end

    it "requires a UDID" do
      expect(error_for { handler.call("input", { "event" => { "type" => "tap" } }, context) }.code).to eq("invalid_configuration")
    end
  end

  describe "waiting through inspect" do
    let(:now) { [ 0.0 ] }
    let(:handler) do
      Ios::Simulator::RelayHandler.new(driver: driver, runner: IosSimulatorFakes::FakeRunner.new,
                                       clock: -> { now[0] }, sleeper: ->(seconds) { now[0] += seconds })
    end

    it "returns at once when nothing is awaited" do
      expect(inspect!).not_to have_key("wait")
      expect(now.first).to eq(0.0)
    end

    it "waits for visible text to appear" do
      polls = 0
      driver.on_describe = ->(d) { d.elements = elements.map { |e| e.with(label: e.label == "General" ? "Wi-Fi Ready" : e.label) } if (polls += 1) == 4 }
      result = inspect!("wait_for_text" => "wi-fi ready", "timeout_ms" => 5000)
      expect(result["wait"]).to include("satisfied" => true, "timed_out" => false)
      expect(result["elements"]).to include(a_hash_including("label" => "Wi-Fi Ready"))
    end

    it "does not count text on an off-screen element as visible" do
      off = Ios::Simulator::Driver::UiElement.new(type: "Cell", label: "Hidden", identifier: nil, value: nil, frame: { x: 0, y: 5000, width: 10, height: 10 }, enabled: true, role: nil, children: [])
      driver.elements = elements + [ off ]
      expect(inspect!("wait_for_text" => "Hidden", "timeout_ms" => 600)["wait"]).to include("satisfied" => false, "timed_out" => true)
    end

    it "times out with the latest snapshot rather than failing" do
      result = inspect!("wait_for_text" => "never", "timeout_ms" => 1000)
      expect(result["wait"]).to include("satisfied" => false, "timed_out" => true)
      expect(result["elements"]).not_to be_empty
    end

    it "waits for a structural change after a generation" do
      generation = inspect!["generation"]
      polls = 0
      driver.on_describe = ->(d) { d.elements = elements.first(2) if (polls += 1) == 3 }
      result = inspect!("wait_for_change" => true, "after_generation" => generation, "timeout_ms" => 5000)
      expect(result["wait"]["satisfied"]).to be(true)
      expect(result["generation"]).to be > generation
    end

    it "waits for a quiet period" do
      result = inspect!("quiet_ms" => 1000, "timeout_ms" => 5000)
      expect(result["wait"]).to include("satisfied" => true)
      expect(result["wait"]["elapsed_ms"]).to be >= 1000
    end

    it "caps the timeout at 30 seconds" do
      result = inspect!("wait_for_text" => "never", "timeout_ms" => 999_999)
      expect(result["wait"]["elapsed_ms"]).to be <= 30_500
    end
  end
end
