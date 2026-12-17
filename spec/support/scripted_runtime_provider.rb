# Deterministic Runtime provider for lifecycle acceptance specs.
#
# A real provider's startup time, crash timing and "late" output are
# wall-clock events. This fixture replaces every one of them with an explicit
# step the spec takes:
#
#   * `start_session` blocks on a gate until the spec calls `script.release!`
#     with the outcome it should produce (success, failure, empty or malformed
#     response). Nothing advances by itself.
#   * Durable deadlines, heartbeat staleness and lease expiry are driven with
#     `travel_to` (the spec freezes and moves the clock); the only real time
#     involved is the tiny MCP caller budget the spec stubs.
#   * The "provider resource" (process, port, checkout marker file) is
#     modelled in `Script#resources`, so a spec can assert exactly what is
#     still alive, what was cleaned up, and that cleanup is idempotent.
#
# See docs/engineering/conventions/runtime-acceptance.md for the procedure.
module ScriptedRuntimeProvider
  GATE_TIMEOUT = 5 # seconds; a spec that never releases the gate fails fast
  SIGN_IN_DOM = "<form>sign in</form>".freeze

  Resource = Struct.new(:session_id, :pid, :port, :marker, :alive, keyword_init: true)

  class Script
    attr_reader :calls, :resources, :stop_failures

    def initialize
      @gate = Queue.new
      @entered = Queue.new
      @calls = Hash.new(0)
      @resources = {}
      @next_port = 4000
      @next_pid = 1000
      @stop_failures = 0
      @mutex = Mutex.new
    end

    # Lets the blocked (or next) `start_session` finish with `outcome`:
    # :succeed, :fail, :empty (nil response) or :malformed (not a Hash).
    def release!(outcome = :succeed) = @gate << outcome

    # Blocks until a provider start has actually begun, so a spec never races
    # the operation thread.
    def wait_for_start!
      Timeout.timeout(GATE_TIMEOUT) { @entered.pop }
    end

    # The provider resource vanished without a stop call (crash, OOM, node loss).
    def disappear!(session_id)
      @mutex.synchronize { resources[session_id]&.alive = false }
    end

    def fail_next_stops!(count) = @mutex.synchronize { @stop_failures = count }

    def alive?(session_id) = resources[session_id]&.alive == true
    def live_resources = resources.values.select(&:alive)
    def live_ports = live_resources.map(&:port)
    def live_pids = live_resources.map(&:pid)
    def markers_present = resources.values.map(&:marker).select { |path| File.exist?(path) }

    def start!(workspace_ref, session)
      calls[:start_session] += 1
      @entered << true
      outcome = Timeout.timeout(GATE_TIMEOUT) { @gate.pop }
      case outcome
      when :fail then raise RuntimeSessionProviders::ConfigurationError, "browser process exited during startup"
      when :empty then nil
      when :malformed then [ 1, 2 ]
      else spawn!(workspace_ref, session)
      end
    end

    def stop!(session_id)
      calls[:stop_session] += 1
      @mutex.synchronize do
        if @stop_failures.positive?
          @stop_failures -= 1
          raise "provider stop failed"
        end
      end
      resource = resources[session_id]
      return true unless resource

      resource.alive = false
      FileUtils.rm_f(resource.marker)
      true
    end

    private

    def spawn!(workspace_ref, session)
      @mutex.synchronize do
        resource = Resource.new(
          session_id: session.id, pid: (@next_pid += 1), port: (@next_port += 1),
          marker: File.join(workspace_ref, ".scripted-runtime-#{session.id}"), alive: true
        )
        File.write(resource.marker, resource.pid.to_s)
        resources[session.id] = resource
        { pid: resource.pid, port: resource.port }
      end
    end
  end

  def self.build_class(script)
    Class.new do
      include Syrus::Plugin::RuntimeSessionProvider

      define_singleton_method(:provider_key) { "scripted" }
      define_singleton_method(:display_name) { "Scripted Provider" }
      define_singleton_method(:detect) { |_repository, config| config[:workspace_path].present? }
      define_singleton_method(:capabilities) { |_repository, _config| { stream: "screenshot", input: %w[pointer] } }

      define_method(:start_session) { |workspace_ref, config| script.start!(workspace_ref, config.fetch(:runtime_session)) }
      define_method(:stop_session) { |session_id| script.stop!(session_id) }
      define_method(:session_live?) { |session_id| script.alive?(session_id) }
      define_method(:logs) { |_session_id, cursor, _options| { entries: [ "line-#{cursor}" ], cursor: cursor.to_i + 1 } }
      define_method(:inspect) { |session_id = nil, _options = nil| { tree: [ { node: SIGN_IN_DOM, session_id: session_id } ] } }
      # Usable output exists only while the provider resource is alive, so a
      # test that sees it for a terminal session has found the split brain.
      define_method(:snapshot) do |session_id, _options|
        script.calls[:snapshot] += 1
        { dom: script.alive?(session_id) ? SIGN_IN_DOM : "" }
      end
    end
  end
end

RSpec.shared_context "with scripted runtime provider" do
  let(:script) { ScriptedRuntimeProvider::Script.new }
  let(:scripted_provider_class) { ScriptedRuntimeProvider.build_class(script) }

  before do
    enable_coding_mode!
    Syrus::PluginRegistry.register_direct(:runtime_session_provider, scripted_provider_class)
  end

  after do
    travel_back
    Syrus::PluginRegistry.reset!
  end
end
