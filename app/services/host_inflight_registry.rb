require "fileutils"
require "json"
require "monitor"
require "tmpdir"

# A host-local record of what admission has promised to Runs that the
# database cannot show yet: a grader's cores (GraderResourceGrant) or a Run's
# memory (RunMemoryBooking) between admission and the moment its processes
# appear as SpawnedProcess rows.
#
# Kept in a file under the host's tmpdir, not in process memory: a pod runs a
# Solid Queue worker process per pool, and Runs are admitted from both the
# `runs` and the `merges` pool. With per-process registries two whole-host
# rspec shards were admitted three seconds apart onto one 8-CPU pod, one from
# each process, and each saw an idle host.
#
# An entry belongs to the process that recorded it and goes when that process
# does, or when its Run reaches a terminal state -- so a crashed or killed
# Run cannot hold a booking forever and no explicit release is required for
# correctness. Queued counts as live: a Run can still be queued while its
# grader builds its environment, and pruning it there would reopen the race
# the registry exists to close.
class HostInflightRegistry
  def initialize(name)
    @name = name
    @monitor = Monitor.new
  end

  def record!(run_id, value)
    return unless run_id

    with_state { |state| state[run_id.to_s] = { "value" => value, "pid" => Process.pid } }
  end

  def delete!(run_id)
    return unless run_id

    with_state { |state| state.delete(run_id.to_s) }
  end

  def reset!
    FileUtils.rm_f(path)
    FileUtils.rm_f(lock_path)
  end

  # { run_id => value } for entries whose Run is live and whose recording
  # process is still running; the rest are pruned.
  def live_entries(excluding_run_id: nil)
    snapshot = with_state(&:dup)
    snapshot.delete(excluding_run_id.to_s) if excluding_run_id
    return {} if snapshot.empty?

    live_ids = Run.where(id: snapshot.keys.map(&:to_i)).where.not(state: Run::TERMINAL_STATES).pluck(:id).to_set
    stale = snapshot.reject { |run_id, entry| live_ids.include?(run_id.to_i) && process_alive?(entry["pid"]) }.keys
    with_state { |state| stale.each { |run_id| state.delete(run_id) } } if stale.any?
    snapshot.except(*stale).to_h { |run_id, entry| [ run_id.to_i, entry["value"] ] }
  rescue StandardError => e
    Rails.logger.warn("[HostInflightRegistry:#{name}] prune failed: #{e.class}: #{e.message}")
    {}
  end

  # Held from reading this host's bookings to recording one, so processes and
  # threads admitting at the same moment see each other's. Reentrant within a
  # thread; across processes an flock. An flock is per open file description,
  # so the thread monitor is what keeps a nested call from locking itself out.
  def with_lock
    @monitor.synchronize do
      depth = lock_depths[name].to_i
      return yield if depth.positive?

      begin
        lock_depths[name] = 1
        FileUtils.mkdir_p(lock_path.dirname)
        File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |file|
          file.flock(File::LOCK_EX)
          yield
        end
      ensure
        lock_depths.delete(name)
      end
    end
  end

  def path = tmp_path("#{name}#{test_suffix}.json")
  def lock_path = tmp_path("#{name}#{test_suffix}.lock")

  private

  attr_reader :name

  def lock_depths = (Thread.current[:syrus_host_inflight_lock_depths] ||= {})

  # An unreadable or corrupt file reads as empty for this decision rather
  # than failing admission.
  def with_state
    FileUtils.mkdir_p(path.dirname)
    File.open(path, File::RDWR | File::CREAT, 0o644) do |file|
      file.flock(File::LOCK_EX)
      raw = file.read
      state = raw.present? ? JSON.parse(raw) : {}
      state = {} unless state.is_a?(Hash)
      result = yield state
      file.rewind
      file.truncate(0)
      file.write(JSON.generate(state))
      result
    end
  rescue SystemCallError, JSON::ParserError => e
    Rails.logger.warn("[HostInflightRegistry:#{name}] unavailable: #{e.class}: #{e.message}")
    yield({})
  end

  def process_alive?(pid)
    return false unless pid.to_i.positive?

    Process.kill(0, pid.to_i)
    true
  rescue Errno::ESRCH
    false
  rescue Errno::EPERM
    true
  end

  def tmp_path(file_name) = Pathname.new(Dir.tmpdir).join(file_name)

  # Parallel test processes share a tmpdir; each needs its own registry.
  def test_suffix
    identity = [ ENV["SYRUS_TEST_DB_NAMESPACE"], ENV["TEST_ENV_NUMBER"] ]
      .filter_map { |part| part.to_s.presence }
      .uniq
      .join("-")
      .gsub(/[^a-zA-Z0-9_.-]/, "-")
    identity.present? ? "-#{identity}" : ""
  end
end
