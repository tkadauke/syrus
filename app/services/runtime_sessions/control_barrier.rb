require "digest"

module RuntimeSessions
  # Serializes provider mutation with operator abort without locking the
  # RuntimeSession row needed by timeout reconciliation. Production uses a
  # connection-scoped MySQL lock across pods; SQLite uses a process-safe file
  # lock for local development and tests.
  class ControlBarrier
    WAIT_SECONDS = 1
    LOCAL_RETRY_INTERVAL = 0.01

    class Unavailable < StandardError; end

    def self.call(runtime_session, &block) = new(runtime_session).call(&block)

    def initialize(runtime_session)
      @runtime_session = runtime_session
    end

    def call
      return with_local_lock { yield } unless connection.adapter_name.match?(/mysql/i)

      acquired = connection.select_value("SELECT GET_LOCK(#{connection.quote(lock_name)}, #{WAIT_SECONDS})").to_i == 1
      raise Unavailable, "runtime session #{@runtime_session.id} control barrier is busy" unless acquired

      yield
    ensure
      connection.select_value("SELECT RELEASE_LOCK(#{connection.quote(lock_name)})") if acquired
    end

    private

    def connection = ActiveRecord::Base.connection

    def lock_name
      "syrus:runtime:#{Digest::SHA256.hexdigest(@runtime_session.id.to_s)[0, 32]}"
    end

    # Keyed by database as well as session id: parallel test workers each run
    # their own database, whose ids all start at 1, so one worker's session 1
    # must not hold another's barrier.
    def lock_directory
      database = ActiveRecord::Base.connection_db_config.database.to_s
      Rails.root.join("tmp", "runtime_operation_locks", Digest::SHA256.hexdigest(database)[0, 16])
    end

    def with_local_lock
      directory = lock_directory
      FileUtils.mkdir_p(directory)
      File.open(directory.join("#{@runtime_session.id}.lock"), File::RDWR | File::CREAT, 0o600) do |file|
        acquire_local_lock!(file)
        yield
      ensure
        file.flock(File::LOCK_UN)
      end
    end

    def acquire_local_lock!(file)
      deadline = monotonic_now + WAIT_SECONDS
      until file.flock(File::LOCK_EX | File::LOCK_NB)
        if monotonic_now >= deadline
          raise Unavailable, "runtime session #{@runtime_session.id} control barrier is busy"
        end

        sleep LOCAL_RETRY_INTERVAL
      end
    end

    # The barrier's own clock, so a spec can move this barrier's time without
    # stubbing Process.clock_gettime for every thread in the process.
    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
