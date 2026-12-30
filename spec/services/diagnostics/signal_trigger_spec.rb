require "rails_helper"

RSpec.describe Diagnostics::SignalTrigger do
  around do |example|
    described_class.instance_variable_set(:@running, false)
    Dir.mktmpdir("diagnostics") { |dir| @diagnostics_dir = dir; example.run }
  ensure
    described_class.instance_variable_set(:@running, false)
  end

  before { allow(described_class).to receive(:directory).and_return(@diagnostics_dir) }

  before { Diagnostics::HeapDiagnostics.register! }

  def write_request(payload) = File.write(described_class.request_path, JSON.generate(payload))

  describe "dispatch" do
    it "routes to the diagnostic the request file names" do
      write_request({ "kind" => "gc_stat" })

      path = described_class.run

      payload = JSON.parse(File.read(path))
      expect(payload).to include("kind" => "gc_stat", "pid" => Process.pid)
      expect(payload["gc_stat"]).to include("heap_live_slots")
    end

    it "names the output after the kind, pid and time so captures never collide" do
      write_request({ "kind" => "gc_stat" })

      path = described_class.run(now: Time.utc(2026, 11, 4, 9, 30, 0))

      expect(File.basename(path)).to eq("gc_stat-#{Process.pid}-20261104T093000.json")
    end

    # A signal is a blunt instrument: the request file may be absent, being
    # rewritten, or name something that no longer exists. None of those should
    # raise out of the trap path or leave the trigger wedged.
    it "reports an unknown kind without raising" do
      write_request({ "kind" => "nope" })

      expect(described_class.run).to be_nil
    end

    it "does nothing when the request file is missing or malformed" do
      expect(described_class.run).to be_nil

      File.write(described_class.request_path, "{not json")
      expect(described_class.run).to be_nil
    end

    it "lets a registered diagnostic return a path it wrote itself" do
      described_class.register("writes_own_file") do |request|
        request.path_for("txt").tap { |path| File.write(path, "hello") }
      end
      write_request({ "kind" => "writes_own_file" })

      path = described_class.run

      expect(File.read(path)).to eq("hello")
    end

    it "survives a diagnostic that raises" do
      described_class.register("explodes") { raise "boom" }
      write_request({ "kind" => "explodes" })

      expect { described_class.run }.not_to raise_error
      expect(described_class.run).to be_nil
    end
  end

  describe "triggering from a trap context" do
    # Two signals in quick succession must not stack two whole-heap walks on a
    # process that is already short of memory.
    # Only the thread the trigger itself starts is the diagnostic's. Keeping
    # whichever thread started last joined a thread some other part of the
    # process had started meanwhile, and the example hung until its timeout.
    it "runs at most one diagnostic at a time" do
      started = Queue.new
      release = Queue.new
      diagnostic_thread = nil
      bystander = nil
      trigger_source = described_class.method(:request).source_location.first
      allow(Thread).to receive(:new).and_wrap_original do |original, *args, &block|
        thread = original.call(*args, &block)
        diagnostic_thread ||= thread if caller_locations(1, 4).any? { |location| location.path == trigger_source }
        thread
      end
      allow(described_class).to receive(:run) do
        started << true
        release.pop
      end

      expect(described_class.request).to be(true)
      started.pop
      bystander = Thread.new { sleep }
      expect(described_class.request).to be(false)
      expect(diagnostic_thread).not_to eq(bystander)
    ensure
      release << true if release
      diagnostic_thread&.join(5)
      bystander&.kill
    end

    it "never raises, and releases the guard when spawning fails" do
      allow(Thread).to receive(:new).and_raise(StandardError, "no threads")

      expect { described_class.request }.not_to raise_error
      allow(Thread).to receive(:new).and_call_original
      allow(described_class).to receive(:run)
      expect(described_class.request).to be(true)
    end
  end
end
