require "rails_helper"

# A compute worker runs several RunJob threads in one process. Each perform
# used to install a process-wide TERM trap and restore the previous one on
# exit, so a job that started before another but finished first restored
# SolidQueue's own handler and removed the other's. On TERM SolidQueue stopped
# polling, but that job never learned of it and kept chaining inline
# successors -- the next grader, say -- on the old code for the whole drain.
#
# The drain is now one process-wide flag set by SolidQueue's worker-stop hook.
RSpec.describe RunJob, "overlapping jobs when the worker stops" do
  include ActiveJob::TestHelper

  let(:job) { Factories.job }
  let(:workflow) { job.latest_workflow }

  before { workflow.update_columns(state: "running", started_at: 2.minutes.ago) }

  def running_run(position)
    step = workflow.steps.create!(kind: "grader", position: position, state: "running", started_at: 1.minute.ago)
    step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
                      state: "running", started_at: 1.minute.ago)
  end

  def queued_run(position)
    step = workflow.steps.create!(kind: "grader", position: position, state: "queued")
    step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
  end

  # Runs the hooks SolidQueue runs as a worker stops polling.
  def stop_worker!
    worker = Struct.new(:process_id).new(nil)
    SolidQueue::Worker.lifecycle_hooks[:stop].each { |hook| hook.call(worker) }
  end

  it "has the second job hand its successor back after the first job finished and the worker stopped" do
    first = running_run(90)
    second = running_run(91)
    successor = nil
    clear_enqueued_jobs

    first_in_step = Queue.new
    second_in_step = Queue.new
    release_first = Queue.new
    release_second = Queue.new
    ran = []

    allow_any_instance_of(described_class).to receive(:perform_step) do |run_job|
      current = run_job.instance_variable_get(:@run)
      ran << current.id
      case current.id
      when first.id
        first_in_step << true
        release_first.pop
      when second.id
        # Created while this job drives the Workflow, so it is held for
        # inline pickup rather than enqueued.
        successor = queued_run(92)
        second_in_step << true
        release_second.pop
      end
    end
    allow_any_instance_of(described_class).to receive(:next_inline_run) do |run_job|
      run_job.instance_variable_get(:@run).id == second.id ? successor : nil
    end

    # The first job starts first and is still in its step when the second
    # starts; the first then finishes, and only then does the worker stop.
    first_thread = Thread.new { described_class.perform_now(first.id) }
    first_in_step.pop
    second_thread = Thread.new { described_class.perform_now(second.id) }
    second_in_step.pop
    release_first << true
    first_thread.join
    stop_worker!
    release_second << true
    second_thread.join

    expect(ran).to contain_exactly(first.id, second.id)
    expect(successor.reload).to be_queued
    expect(enqueued_jobs.select { |entry| entry[:job] == RunJob }.map { |entry| entry[:args].first }).to include(successor.id)
  end

  # The loop read the drain flag twice: once to decide whether to keep the
  # successor held, once to decide whether to run it. A stop between the two
  # kept it held (so it was not handed back) and then broke out without
  # running it: queued with no queue job until the reconciler noticed (F162).
  it "hands the successor back when the worker stops between deciding and running" do
    current = running_run(90)
    successor = queued_run(91)
    clear_enqueued_jobs
    ran = []
    allow_any_instance_of(described_class).to receive(:perform_step) { |run_job| ran << run_job.instance_variable_get(:@run).id }
    allow_any_instance_of(described_class).to receive(:next_inline_run) do |run_job|
      run_job.instance_variable_get(:@run).id == current.id ? successor : nil
    end
    allow_any_instance_of(described_class).to receive(:shutdown_requested?).and_return(false, true)
    Thread.current[::Run::INLINE_HELD_RUN_IDS] = [ successor.id ]

    described_class.perform_now(current.id)

    ran_successor = ran.include?(successor.id)
    handed_back = enqueued_jobs.select { |entry| entry[:job] == RunJob }.map { |entry| entry[:args].first }.include?(successor.id)
    expect(ran_successor || handed_back).to be(true)
  end

  it "does not install a TERM trap of its own" do
    run = running_run(90)
    allow_any_instance_of(described_class).to receive(:perform_step)
    allow_any_instance_of(described_class).to receive(:next_inline_run).and_return(nil)
    expect(Signal).not_to receive(:trap)

    described_class.perform_now(run.id)
  end

  it "marks the process draining from SolidQueue's worker-stop hook" do
    expect { stop_worker! }.to change { Syrus::QueueDrain.local_draining? }.from(false).to(true)
  end
end
