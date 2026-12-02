require "rails_helper"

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
    it "retries execution acquisition on the #{queue} queue without invoking a handler" do
      job = Factories.job_record(issue_title: "RunJob lock-wait reproduction")
      run = job.initial_run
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
        executor.instance_variable_set(:@run, Run.find(run.id))
        executor.instance_variable_set(:@step, run.step)
        executor.instance_variable_set(:@workflow, run.workflow)
        executor.instance_variable_set(:@job, job)

        expect(executor.send(:acquire_run_execution!)).to be(true)
      ensure
        connection.execute("SET SESSION innodb_lock_wait_timeout = #{previous_timeout}") if previous_timeout
      end

      Process.wait(holder)
      holder = nil
      expect(run.reload).to be_running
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
    ready_reader, ready_writer = IO.pipe
    holder = fork do
      ready_reader.close
      ActiveRecord::Base.connection_handler.clear_all_connections!
      ActiveRecord::Base.connection_pool.with_connection do
        Job.transaction do
          Job.lock.find(job.id)
          ready_writer.write("1")
          ready_writer.close
          sleep 4.2
        end
      end
      exit! 0
    end
    ready_writer.close
    expect(ready_reader.read(1)).to eq("1")
    ready_reader.close

    attempts = 0
    executor = PollMergeStateJob.new
    allow(executor).to receive(:poll_merge_state) do |job_id|
      attempts += 1
      Job.find(job_id).update!(mergeability_checked_at: Time.current)
    end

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
    expect(attempts).to be > 3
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
