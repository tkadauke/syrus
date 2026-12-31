require "rails_helper"

RSpec.describe "scheduled-task occurrence concurrency", :ci_only do
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  before do
    skip "MySQL row locking is required" unless ActiveRecord::Base.connection.adapter_name.match?(/mysql|trilogy/i)
    skip "forked worker processes are required" unless Process.respond_to?(:fork)

    clear_enqueued_jobs
    @user = Factories.user
    @repository = Factories.repository(user: @user)
    @task = ScheduledTasks::Task.create!(
      user: @user, repository: @repository,
      name: "Concurrent schedule", prompt: "Do the work",
      kind: "cron", cron_expression: "0 * * * *", minute_offset: 1,
      pr_pileup_policy: "skip"
    )
  end

  after do
    next unless @task

    @task.jobs.find_each(&:destroy!)
    @task.destroy!
    @repository.destroy!
    complete_memory_offboarding!(@user)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "converges two-worker and ten-worker poll cohorts for distinct occurrences" do
    first_due_at = Time.current.utc.change(min: 2, sec: 0, usec: 0)
    second_due_at = first_due_at + 1.hour
    exceptions_before = BackendExceptionEvent.where(job_class: ScheduledTasks::FireDueTaskJob.name).count

    freeze_time first_due_at do
      2.times { PollScheduledTasksJob.perform_now }
    end
    expect(enqueued_jobs.count { |entry| entry.fetch(:job) == ScheduledTasks::FireDueTaskJob }).to eq(2)
    expect(run_in_worker_processes(first_due_at, count: 2)).to be_empty

    clear_enqueued_jobs
    freeze_time second_due_at do
      2.times { PollScheduledTasksJob.perform_now }
    end
    expect(enqueued_jobs.count { |entry| entry.fetch(:job) == ScheduledTasks::FireDueTaskJob }).to eq(2)
    expect(run_in_worker_processes(second_due_at, count: 10)).to be_empty

    # Duplicate and out-of-order deliveries arrive in uneven bursts after the
    # occurrence has committed. Every cohort must reread the same receipt.
    [ 3, 7, 2 ].each do |count|
      expect(run_in_worker_processes(second_due_at, count: count)).to be_empty
    end
    expect(run_in_worker_processes(first_due_at, count: 2)).to be_empty

    expect(@task.jobs.count).to eq(2)
    expect(@task.occurrences.order(:due_at).pluck(:due_at)).to eq(
      [ first_due_at.beginning_of_hour, second_due_at.beginning_of_hour ]
    )
    expect(@task.jobs.where(scheduled_task_occurrence_id: @task.occurrences.select(:id)).count).to eq(2)
    expect(@task.reload.last_fired_at).to eq(second_due_at)
    expect(@task.consecutive_failure_count).to eq(0)
    expect(BackendExceptionEvent.where(job_class: ScheduledTasks::FireDueTaskJob.name).count).to eq(exceptions_before)
  end

  it "recovers in a fresh worker after crashes at every persistence boundary" do
    due_at = Time.current.utc.change(min: 2, sec: 0, usec: 0)
    boundary_tasks = %i[claim job receipt].to_h do |boundary|
      task = ScheduledTasks::Task.create!(
        user: @user, repository: @repository,
        name: "Crash at #{boundary}", prompt: "Do the work",
        kind: "cron", cron_expression: "0 * * * *", minute_offset: 1,
        pr_pileup_policy: "pile"
      )
      [ boundary, task ]
    end

    boundary_tasks.each do |boundary, task|
      crash_worker_after(task.id, due_at, boundary: boundary)

      expect(task.jobs.count).to eq(0)
      expect(task.occurrences.count).to eq(1)
      expect(task.reload.last_fired_at).to be_nil

      expect(run_in_worker_processes(due_at, count: 2, task_id: task.id)).to be_empty
      expect(task.jobs.count).to eq(1)
      expect(task.occurrences.sole).to have_attributes(job_id: task.jobs.sole.id, completed_at: be_present)
      expect(task.reload.last_fired_at).to eq(due_at)
    end
  ensure
    boundary_tasks&.each_value do |task|
      task.jobs.find_each(&:destroy!)
      task.destroy!
    end
  end

  def run_in_worker_processes(due_at, count:, task_id: @task.id)
    workers = count.times.map do
      ready_reader, ready_writer = IO.pipe
      start_reader, start_writer = IO.pipe
      result_reader, result_writer = IO.pipe
      pid = fork do
        ready_reader.close
        start_writer.close
        result_reader.close
        ActiveRecord::Base.connection_handler.clear_all_connections!
        ready_writer.write("ready")
        ready_writer.close
        start_reader.read(1)
        start_reader.close
        error = nil
        begin
          ActiveRecord::Base.connection_pool.with_connection do
            task = ScheduledTasks::Task.find(task_id)
            ScheduledTasks::FireDueTaskJob.perform_now(task, due_at)
          end
        rescue StandardError => exception
          error = [ exception.class.name, exception.message ]
        ensure
          Marshal.dump(error, result_writer)
          result_writer.close
          ActiveRecord::Base.connection_handler.clear_all_connections!
          exit!(error ? 1 : 0)
        end
      end
      ready_writer.close
      start_reader.close
      result_writer.close
      { pid:, ready_reader:, start_writer:, result_reader: }
    end

    workers.each { |worker| expect(worker.fetch(:ready_reader).read).to eq("ready") }
    workers.each do |worker|
      worker.fetch(:start_writer).write("x")
      worker.fetch(:start_writer).close
    end
    workers.filter_map do |worker|
      error = Marshal.load(worker.fetch(:result_reader)) # rubocop:disable Security/MarshalLoad
      Process.wait(worker.fetch(:pid))
      error
    ensure
      worker.fetch(:ready_reader).close
      worker.fetch(:result_reader).close
    end
  end

  def crash_worker_after(task_id, due_at, boundary:)
    boundary_reader, boundary_writer = IO.pipe
    pid = fork do
      boundary_reader.close
      ActiveRecord::Base.connection_handler.clear_all_connections!
      ActiveRecord::Base.connection_pool.with_connection do
        task = ScheduledTasks::Task.find(task_id)
        case boundary
        when :claim
          install_crashing_claim(boundary_writer)
          ScheduledTasks::FireDueTaskJob.perform_now(task, due_at)
        when :job
          install_crashing_job_handler(task_id, boundary_writer)
          ScheduledTasks::FireDueTaskJob.perform_now(task, due_at)
        when :receipt
          install_crashing_receipt(boundary_writer)
          ScheduledTasks::FireDueTaskJob.perform_now(task, due_at)
        end
      end
      exit!(1)
    end
    boundary_writer.close

    ready = IO.select([ boundary_reader ], nil, nil, 60)
    raise "worker did not reach #{boundary} boundary" unless ready && boundary_reader.read(1) == "x"

    Process.kill("KILL", pid)
    Process.wait(pid)
  ensure
    begin
      if pid
        Process.kill("KILL", pid)
        Process.wait(pid)
      end
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    boundary_reader&.close
    boundary_writer&.close unless boundary_writer&.closed?
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def install_crashing_job_handler(task_id, boundary_writer)
    crash_wait = -> { signal_boundary_and_wait(boundary_writer) }
    handler = Class.new(ScheduledTasks::FireHandlers::Base) do
      define_method(:fire!) do |now:|
        Job.create!(
          user: task.user, repository: task.repository, kind: "direct",
          scheduled_task_id: task.id, origin: "scheduled_tasks", origin_id: task.id.to_s,
          issue_title: "Crash after Job insert", issue_body: now.iso8601, issue_number: nil,
          **occurrence_job_attributes
        ).tap { crash_wait.call }
      end
    end
    ScheduledTasks::FireHandlers.register(target: :crash_test, handler:) { |candidate| candidate.id == task_id }
  end

  def install_crashing_claim(boundary_writer)
    crash_wait = -> { signal_boundary_and_wait(boundary_writer) }
    crash = Module.new do
      define_method(:claim_occurrence) do |window_start|
        super(window_start).tap { crash_wait.call }
      end
    end
    ScheduledTasks::Fire.prepend(crash)
  end

  def install_crashing_receipt(boundary_writer)
    crash_wait = -> { signal_boundary_and_wait(boundary_writer) }
    crash = Module.new do
      define_method(:complete!) do |**_attributes|
        crash_wait.call
      end
    end
    ScheduledTasks::Occurrence.prepend(crash)
  end

  def signal_boundary_and_wait(writer)
    writer.write("x")
    writer.close
    Process.kill("STOP", Process.pid)
  end
end
