require "rails_helper"

RSpec.describe "Job definition update concurrency" do
  self.use_transactional_tests = false

  before do
    skip "SQLite does not implement row-level SELECT FOR UPDATE locking" unless mysql?

    @user = Factories.user
    @repository = Factories.repository(user: @user)
    @job = Factories.job_with_run(
      user: @user,
      repository: @repository,
      state: "queued",
      issue_title: "Original title",
      issue_body: "Original description"
    )
  end

  after do
    next unless mysql?

    @job&.destroy!
    @repository&.destroy!
    complete_memory_offboarding!(@user)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "serializes a definition edit behind a concurrent execution start" do
    start_persisted = Queue.new
    release_start = Queue.new
    updater_entered = Queue.new
    results = Queue.new

    starter = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Workflow.transaction do
          workflow = Workflow.find(@job.workflows.first.id)
          workflow.start!
          start_persisted << true
          release_start.pop
        end
      end
    rescue StandardError => e
      results << e
    end

    raise "execution starter did not persist the start" unless start_persisted.pop(timeout: 60)
    updater = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        updater_entered << connection.select_value("SELECT CONNECTION_ID()")
        JobDefinitionUpdater.new(Job.find(@job.id)).update!(title: "Late title")
      end
    rescue StandardError => e
      results << e
    end

    connection_id = updater_entered.pop(timeout: 60)
    raise "definition updater did not acquire a connection" unless connection_id

    # Wait for the updater's locking read while the starter owns the row.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
    loop do
      processes = ActiveRecord::Base.connection.select_all("SHOW FULL PROCESSLIST")
      query = processes.find { |row| row["Id"].to_i == connection_id.to_i }&.fetch("Info")
      break if query.to_s.match?(/FROM `?jobs`?.*FOR UPDATE/i)

      raise "definition updater finished before execution committed" unless updater.alive?
      raise "definition updater never reached its locking read" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      Thread.pass
    end

    release_start << true
    starter.join(60) || raise("execution starter did not commit")
    updater.join(60) || raise("definition updater did not finish")

    errors = []
    errors << results.pop until results.empty?
    expect(errors).to contain_exactly(an_instance_of(JobDefinitionUpdater::Immutable))
    expect(@job.reload).to have_attributes(
      issue_title: "Original title",
      issue_body: "Original description",
      state: "running"
    )
  ensure
    release_start << true if starter&.alive?
    starter&.join(60)
    updater&.join(60)
  end

  def mysql?
    ActiveRecord::Base.connection.adapter_name == "Mysql2"
  end
end
