require "json"
require "socket"

# Shuts down iOS simulators a Mac worker left booted once the host is idle.
#
# `xcodebuild test -destination 'platform=iOS Simulator,...'` boots the
# simulator it needs and leaves it running, and so does an agent that boots
# one with simctl. Nothing in a Run shuts them down, and each booted device is
# a few hundred processes and tens of gigabytes of memory on the host, kept
# for as long as the worker runs.
#
# A Run cannot shut down its own simulators when it finishes: every Run on a
# host shares the worker account's devices, and two Runs testing on the same
# device model use the same device, so one Run's cleanup would kill another's
# tests. Instead this waits until the host has had no work for IDLE_AFTER --
# no unfinished work process, and none that finished within the window -- and
# then shuts down every booted device. It re-checks just before each shutdown,
# so a Run that starts meanwhile keeps its simulator.
#
# A simulator owned by an active `ios_simulator` runtime session is never shut
# down, however idle the host looks: the session records the device's UDID,
# and a Runtime may sit unused between agent turns for longer than IDLE_AFTER.
# While a session on this worker is still choosing its device (active, no UDID
# yet) nothing is reaped, since the device it is about to claim is unknowable.
#
# Only process kinds that can drive a simulator count as work. The worker also
# spawns housekeeping processes on its own schedule -- a disk-usage `df` every
# minute among them -- and counting those kept every Mac host permanently
# "busy", so its simulators were never shut down.
class IosSimulatorReaper
  IDLE_AFTER = 10.minutes
  # Process kinds that are Run, chat, or preview work and may be using a
  # simulator: agents (and the commands they run), graders, build/prepare and
  # deterministic steps, deploys, chat shell commands, runtime sessions, and
  # previews. An allowlist, so a new housekeeping kind cannot silently keep
  # hosts busy forever.
  WORK_KINDS = %w[
    agent grader builder prepare format generate dependency_audit deploy
    chat_shell_command runtime_session preview
  ].freeze
  # Every other SpawnedProcess kind: the worker's probes and periodic samples,
  # source/archive plumbing, media transcoding, speech-to-text, chat workspace
  # setup, and this reaper's own simctl calls. None of them drive a simulator.
  HOUSEKEEPING_KINDS = %w[
    git chat_prepare chat_stt runtime_probe media archive filesystem diagnostic
  ].freeze
  COMMAND_TIMEOUT = 60
  RUNTIME_PROVIDER_KEY = "ios_simulator".freeze
  UDID_METADATA_KEY = "simulator_udid".freeze

  Result = Data.define(:status, :shut_down)

  def self.call(...) = new(...).call

  def initialize(hostname: Socket.gethostname, now: Time.current, shell: nil, worker_key: nil)
    @hostname = hostname
    @worker_key = worker_key
    @now = now
    @shell = shell || method(:run_simctl)
  end

  def call
    return Result.new(status: "busy", shut_down: []) if busy?

    owned = runtime_session_devices
    return Result.new(status: "busy", shut_down: []) if owned == :unknown

    booted = booted_devices - owned
    return Result.new(status: "idle", shut_down: []) if booted.empty?

    shut_down = booted.each_with_object([]) do |udid, done|
      break done if busy?

      stopped = RuntimeRelay.with_worker_resource_lock(worker_key) do
        # Claim acquisition uses this same worker lock, making the final
        # observation and shutdown atomic with respect to new claims.
        claimed = runtime_session_devices
        next :busy if claimed == :unknown
        next false if claimed.include?(udid)

        ok, _output = @shell.call([ "xcrun", "simctl", "shutdown", udid ])
        ok
      end
      break done if stopped == :busy
      done << udid if stopped
    end
    Rails.logger.info("[IosSimulatorReaper] shut down #{shut_down.size} idle simulator(s) on #{@hostname}: #{shut_down.join(', ')}") if shut_down.any?
    Result.new(status: "reaped", shut_down: shut_down)
  end

  private

  def busy?
    SpawnedProcess.where(hostname: @hostname, kind: WORK_KINDS)
      .where("finished_at IS NULL OR finished_at > ?", @now - IDLE_AFTER)
      .exists?
  end

  # UDIDs of simulators held by active runtime sessions on this worker, or
  # :unknown when a session is active but has not yet recorded its device.
  def runtime_session_devices
    sessions = RuntimeSession.active.for_provider(RUNTIME_PROVIDER_KEY).to_a
    sessions = sessions.select { |session| session.relay_worker_key == worker_key }
    return :unknown if sessions.any? { |session| session.metadata[UDID_METADATA_KEY].blank? }

    sessions.map { |session| session.metadata[UDID_METADATA_KEY] }
  end

  def worker_key = @worker_key ||= WorkerStorageIdentity.key

  def booted_devices
    ok, output = @shell.call([ "xcrun", "simctl", "list", "devices", "booted", "-j" ])
    return [] unless ok

    JSON.parse(output.to_s).fetch("devices", {}).values.flatten
      .select { |device| device["state"] == "Booted" }
      .filter_map { |device| device["udid"].presence }
  rescue JSON::ParserError
    []
  end

  def run_simctl(argv)
    capture = ProcessRunner.new(
      env: ENV.to_h.slice("HOME", "USER", "LOGNAME", "PATH", "TMPDIR"), command: argv,
      mounts: ProcessRunner.probe_mounts, network: "prepare", timeout: COMMAND_TIMEOUT, kind: "diagnostic"
    ).capture
    [ capture.success?, capture.stdout ]
  end
end
