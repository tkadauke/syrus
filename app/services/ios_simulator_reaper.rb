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
# no unfinished process, and none that finished within the window -- and then
# shuts down every booted device. It re-checks just before each shutdown, so a
# Run that starts meanwhile keeps its simulator.
class IosSimulatorReaper
  IDLE_AFTER = 10.minutes
  # Processes that are not work: the worker's own probes, and this reaper's
  # simctl calls.
  NON_WORK_KINDS = %w[runtime_probe diagnostic].freeze
  COMMAND_TIMEOUT = 60

  Result = Data.define(:status, :shut_down)

  def self.call(...) = new(...).call

  def initialize(hostname: Socket.gethostname, now: Time.current, shell: nil)
    @hostname = hostname
    @now = now
    @shell = shell || method(:run_simctl)
  end

  def call
    return Result.new(status: "busy", shut_down: []) if busy?

    booted = booted_devices
    return Result.new(status: "idle", shut_down: []) if booted.empty?

    shut_down = booted.each_with_object([]) do |udid, done|
      break done if busy?

      ok, _output = @shell.call([ "xcrun", "simctl", "shutdown", udid ])
      done << udid if ok
    end
    Rails.logger.info("[IosSimulatorReaper] shut down #{shut_down.size} idle simulator(s) on #{@hostname}: #{shut_down.join(', ')}") if shut_down.any?
    Result.new(status: "reaped", shut_down: shut_down)
  end

  private

  def busy?
    SpawnedProcess.where(hostname: @hostname).where.not(kind: NON_WORK_KINDS)
      .where("finished_at IS NULL OR finished_at > ?", @now - IDLE_AFTER)
      .exists?
  end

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
