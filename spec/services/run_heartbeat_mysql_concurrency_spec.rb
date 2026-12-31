require "rails_helper"

RSpec.describe "Run heartbeat MySQL lock contention" do
  self.use_transactional_tests = false

  before do
    skip "MySQL row locking is required" unless ActiveRecord::Base.connection.adapter_name == "Mysql2"

    @job = Factories.job_with_run(
      workflow_attrs: { state: "running" },
      step_attrs: { kind: "grader", state: "running" },
      run_attrs: { agent_provider: "codex", state: "running", started_at: 1.minute.ago, last_heartbeat_at: 1.minute.ago }
    )
    @run = @job.runs.last
  end

  after do
    next unless @run

    @job.destroy!
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "keeps a grader log stream and its primary result alive past the bounded lock wait" do
    lock_acquired = Queue.new
    release_lock = Queue.new
    errors = Queue.new
    locker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Run.transaction do
          Run.lock.find(@run.id)
          lock_acquired << true
          release_lock.pop
        end
      end
    rescue StandardError => e
      errors << e
    end
    raise "Locker did not acquire the run row" unless lock_acquired.pop(timeout: 60)

    handler = Class.new(Steps::Base) do
      def call
        log("grader output under contention", kind: "grade_log")
      end
    end
    expect { handler.new(@run).call }.not_to raise_error
    expect(@run.job_logs.where(chunk: "grader output under contention").count).to eq(1)

    release_lock << true
    locker.join
    raise errors.pop unless errors.empty?

    @run.reload
    @run.succeed!
    @run.save!
    expect(@run.reload).to be_succeeded
  ensure
    release_lock << true if locker&.alive?
    locker&.join
  end
end
