require "rails_helper"
require "ostruct"

RSpec.describe RunJob, "MySQL lifecycle lock waits", :ci_only do
  self.use_transactional_tests = false

  before do
    skip "MySQL row locking is required" unless ActiveRecord::Base.connection.adapter_name == "Mysql2"
  end

  after do
    Job.where(issue_title: "RunJob lock-wait reproduction").find_each(&:destroy!)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  %w[runs merges].each do |queue|
    it "runs the #{queue} queue handler once after acquisition contention clears" do
      job = Factories.job_record(issue_title: "RunJob lock-wait reproduction")
      run = job.initial_run
      handler_calls = 0
      handler_class = Class.new(Steps::Base) do
        define_method(:call) do
          handler_calls += 1
          workflow.set_artifact!("lock_wait_handler", { "calls" => handler_calls })
        end
      end
      allow(Steps).to receive(:handler_for).and_return(handler_class)
      allow(RunHostAdmission).to receive(:call) do |run:, **|
        RunHostAdmission::Decision.new(
          action: "admit",
          reason: "mysql_lock_wait_regression",
          delay: nil,
          details: { "run_id" => run.id }
        )
      end
      allow_any_instance_of(described_class).to receive(:next_inline_run).and_return(nil)
      ready_reader, ready_writer = IO.pipe
      holder = fork do
        ready_reader.close
        ActiveRecord::Base.connection_handler.clear_all_connections!
        ActiveRecord::Base.connection_pool.with_connection do
          Run.transaction do
            Run.lock.find(run.id)
            ready_writer.write("1")
            ready_writer.close
            # Longer than the former three one-second waits. This reproduces
            # the production exhaustion shape instead of merely proving that
            # one retry works.
            sleep 4.2
          end
        end
        exit! 0
      end
      ready_writer.close
      expect(ready_reader.read(1)).to eq("1")
      ready_reader.close

      ActiveRecord::Base.connection_handler.clear_all_connections!
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        previous_timeout = connection.select_value("SELECT @@SESSION.innodb_lock_wait_timeout").to_i
        connection.execute("SET SESSION innodb_lock_wait_timeout = 1")
        executor = described_class.new
        executor.queue_name = queue
        executor.perform(run.id)
      ensure
        connection.execute("SET SESSION innodb_lock_wait_timeout = #{previous_timeout}") if previous_timeout
      end

      Process.wait(holder)
      holder = nil
      expect(handler_calls).to eq(1)
      expect(run.reload).to be_succeeded
      expect(run.workflow.reload.artifact("lock_wait_handler")).to eq("calls" => 1)
      expect(run.workflow.workflow_artifact_values.where(key: "lock_wait_handler").count).to eq(1)
      expect(Run.where(id: run.id).count).to eq(1)
      expect(run.step.runs.count).to eq(1)
      expect(StateTransition.where(subject: run, to_state: "running").count).to eq(1)
      expect(StateTransition.where(subject: run.step, to_state: "running").count).to eq(1)
    ensure
      if holder
        unless Process.waitpid(holder, Process::WNOHANG)
          Process.kill("TERM", holder)
          Process.wait(holder)
        end
      end
    end
  end

  it "retries a merge-state Job-row write past the former lock-wait budget" do
    job = Factories.job_record(issue_title: "RunJob lock-wait reproduction", pr_number: 17)
    pull_request_calls = 0
    close_calls = 0
    pull_request = OpenStruct.new(
      merged: true,
      merge_commit_sha: "abc123",
      state: "closed",
      mergeable: true,
      mergeable_state: "clean",
      labels: [],
      head: OpenStruct.new(repo: OpenStruct.new(full_name: job.repository.slug), sha: "head"),
      base: OpenStruct.new(repo: OpenStruct.new(full_name: job.repository.slug), ref: "main", sha: "base")
    )
    allow_any_instance_of(GithubClient).to receive(:pull_request) do
      pull_request_calls += 1
      pull_request
    end
    allow_any_instance_of(GithubClient).to receive(:clear_api_blocked!)
    allow(PullRequestMergeCloser).to receive(:call) do
      close_calls += 1
    end
    allow(WorkUnits::Ownership).to receive(:active_for_job?).and_return(false)
    allow(RebaseWorkflowSelector).to receive(:active_for_stack?).and_return(false)
    ready_reader, ready_writer = IO.pipe
    holder = fork do
      ready_reader.close
      ActiveRecord::Base.connection_handler.clear_all_connections!
      ActiveRecord::Base.connection_pool.with_connection do
        Job.transaction do
          Job.lock.find(job.id)
          ready_writer.write("1")
          ready_writer.close
          # MergeabilityRecorder has its own three-attempt persistence retry.
          # Hold the row beyond the former three outer poll attempts, each of
          # which exhausts that inner budget, so only the expanded outer
          # PollMergeStateJob budget can recover.
          sleep 10.2
        end
      end
      exit! 0
    end
    ready_writer.close
    expect(ready_reader.read(1)).to eq("1")
    ready_reader.close

    executor = PollMergeStateJob.new

    ActiveRecord::Base.connection_handler.clear_all_connections!
    ActiveRecord::Base.connection_pool.with_connection do |connection|
      previous_timeout = connection.select_value("SELECT @@SESSION.innodb_lock_wait_timeout").to_i
      connection.execute("SET SESSION innodb_lock_wait_timeout = 1")
      executor.perform(job.id)
    ensure
      connection.execute("SET SESSION innodb_lock_wait_timeout = #{previous_timeout}") if previous_timeout
    end

    Process.wait(holder)
    holder = nil
    expect(pull_request_calls).to be > 3
    expect(close_calls).to eq(1)
    expect(job.reload.mergeability_checked_at).to be_present
    expect(Job.where(id: job.id).count).to eq(1)
    expect(job.workflows.count).to eq(1)
    expect(job.runs.count).to eq(1)
  ensure
    if holder
      unless Process.waitpid(holder, Process::WNOHANG)
        Process.kill("TERM", holder)
        Process.wait(holder)
      end
    end
  end
end
