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
  include InlineRunHandlers

  let_it_be(:job) { Factories.job }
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

    allow_any_instance_of(described_class).to receive(:perform_step) do
      current = Thread.current.fetch(:syrus_current_run)
      ran << current.id
      case current.id
      when first.id
        first_in_step << true
        release_first.pop
      when second.id
        # Created while this job drives the Workflow, so it is held for
        # inline pickup rather than enqueued.
        successor = queued_run(92)
        second.step.update!(next_step_id: successor.step_id)
        second_in_step << true
        release_second.pop
      end
    end

    # The first job starts first and is still in its step when the second
    # starts; the first then finishes, and only then does the worker stop.
    first_thread = Thread.new { described_class.perform_now(first.id) }
    Timeout.timeout(60, Timeout::Error, "first worker never entered its step") { first_in_step.pop }
    second_thread = Thread.new { described_class.perform_now(second.id) }
    Timeout.timeout(60, Timeout::Error, "second worker never entered its step") { second_in_step.pop }
    release_first << true
    Timeout.timeout(60, Timeout::Error, "first worker never finished") { first_thread.value }
    stop_worker!
    release_second << true
    Timeout.timeout(60, Timeout::Error, "second worker never finished") { second_thread.value }

    expect(ran).to contain_exactly(first.id, second.id)
    expect(successor.reload).to be_queued
    expect(enqueued_jobs.select { |entry| entry[:job] == RunJob }.map { |entry| entry[:args].first }).to include(successor.id)
  ensure
    release_first << true
    release_second << true
    [ first_thread, second_thread ].compact.each { |thread| thread.kill.join if thread.alive? }
  end

  # The loop read the drain flag twice: once to decide whether to keep the
  # successor held, once to decide whether to run it. A stop between the two
  # kept it held (so it was not handed back) and then broke out without
  # running it: queued with no queue job until the reconciler noticed (F162).
  it "hands the successor back when the worker stops between deciding and running" do
    current = queued_run(90)
    successor = nil
    clear_enqueued_jobs
    ran = drive_inline(current, successor_kind: "grader") do
      successor = queued_run(91)
      current.step.update!(next_step_id: successor.step_id)
      allow(Syrus::QueueDrain).to receive(:local_draining?).and_return(false, true)
    end

    ran_successor = ran.include?(successor.id)
    handed_back = enqueued_jobs.any? { |entry| entry[:job] == RunJob && entry[:args].first == successor.id }
    expect([ ran_successor, handed_back ].count(true)).to eq(1)
  end

  it "does not install a TERM trap of its own" do
    run = queued_run(90)
    expect(Signal).not_to receive(:trap)

    expect(drive_inline(run, successor_kind: "grader") { }).to include(run.id)
  end

  it "marks the process draining from SolidQueue's worker-stop hook" do
    expect { stop_worker! }.to change { Syrus::QueueDrain.local_draining? }.from(false).to(true)
  end
end
