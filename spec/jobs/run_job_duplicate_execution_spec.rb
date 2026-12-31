require "rails_helper"

# A production grader fan-out Run was executed twice at once. Two RunJobs of
# one Job (two Runs of its prepare Step) each succeeded the Step -- the second
# from a stale copy -- so the chain advanced twice, and both then picked up
# the newest queued fan-out Run inline. Each claimed it queued -> running:
# under MySQL's REPEATABLE READ the second claim's plain re-read answered from
# a snapshot taken before the first claim committed. The two executions raced
# on the Run's log sequence and one failed the Step.
#
# SQLite has no such snapshot, so these examples stage the stale read by
# making the in-memory record's reload a no-op while the row holds the
# committed truth.
RSpec.describe RunJob, "duplicate execution of one Run" do
  include ActiveJob::TestHelper

  let_it_be(:job) { Factories.job }
  let(:workflow) { job.latest_workflow }

  before do
    workflow.update_columns(state: "running", started_at: 2.minutes.ago)
  end

  def pin_stale_read(record)
    allow(record).to receive(:reload).and_return(record)
  end

  describe "claiming a queued Run" do
    let(:step) { workflow.steps.create!(kind: "grader_fanout", position: 99, state: "queued") }
    let(:run) do
      step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
    end

    it "lets only one of two performs that both read the Run as queued start it" do
      stale_copy = Run.find(run.id)
      executions = []
      handler = Class.new(Steps::Base) do
        define_method(:call) do
          executions << run.id
          raise Steps::Base::RunEndedExternally
        end
      end
      allow(Steps).to receive(:handler_for).and_call_original
      allow(Steps).to receive(:handler_for).with(step.kind).and_return(handler)
      allow(WorkflowActivity).to receive(:record!).and_call_original

      described_class.perform_now(run.id)
      expect(run.reload).to have_attributes(state: "running", execution_attempt: 1)

      # Deliver the second worker's pre-claim read through the normal entry point.
      pin_stale_read(stale_copy)
      expect(stale_copy).to be_queued
      allow(Run).to receive(:find).and_call_original
      allow(Run).to receive(:find).with(run.id).and_return(stale_copy)
      described_class.perform_now(run.id)

      expect(executions).to eq([ run.id ])
      expect(WorkflowActivity).to have_received(:record!).with(hash_including(run: run, event_type: "run_started")).once
      expect(run.reload).to have_attributes(state: "running", execution_attempt: 1)
      starts = StateTransition.where(subject_type: "Run", subject_id: run.id, event_name: "start")
      expect(starts.count).to eq(1)
    end
  end

  describe "a second delivery of a Run another perform is executing" do
    let(:step) { workflow.steps.create!(kind: "grader_fanout", position: 99, state: "running", started_at: 1.minute.ago) }
    let(:run) do
      step.runs.create!(
        job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
        state: "running", started_at: 1.minute.ago, last_heartbeat_at: 5.seconds.ago, execution_attempt: 1
      )
    end

    it "exits without running the handler, logging, or touching the Run" do
      allow(Steps).to receive(:handler_for).and_call_original
      before_state = run.reload.attributes.slice("state", "execution_attempt", "started_at", "finished_at")

      described_class.perform_now(run.id)

      expect(Steps).not_to have_received(:handler_for)
      expect(run.job_logs.count).to eq(0)
      expect(run.reload.attributes.slice("state", "execution_attempt", "started_at", "finished_at")).to eq(before_state)
      expect(step.reload).to be_running
    end
  end

  describe "two Runs of one Step succeeding together" do
    let(:step) { workflow.steps.create!(kind: "prepare", position: 99, state: "running", started_at: 3.minutes.ago) }
    let(:first_run) { step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider) }
    let(:second_run) { step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider) }

    it "advances the chain once, not once per Run" do
      first_id = first_run.id
      second_id = second_run.id
      handler = Class.new(Steps::Base) do
        define_method(:call) do
          RunJob.perform_now(first_id) if run.id == second_id
        end
      end
      allow(Steps).to receive(:handler_for).and_call_original
      allow(Steps).to receive(:handler_for).with(step.kind).and_return(handler)
      allow(Steps::LifecyclePropagation).to receive(:succeeded!)

      # After the nested perform commits, plain reads in the outer perform
      # still see its running Step. Locking reads see the committed row.
      stale = false
      allow_any_instance_of(Step).to receive(:reload).and_wrap_original do |original, *args|
        record = original.receiver
        if record == step && record.running? && args.empty? && Step.where(id: step.id, state: "succeeded").exists?
          stale = true
          record
        else
          original.call(*args)
        end
      end

      described_class.perform_now(second_id)

      expect(stale).to be(true)
      expect(Step.find(step.id)).to be_succeeded
      expect(first_run.reload).to be_succeeded
      expect(second_run.reload).to be_succeeded
      expect(Steps::LifecyclePropagation).to have_received(:succeeded!).once
      successes = StateTransition.where(subject_type: "Step", subject_id: step.id, event_name: "succeed")
      expect(successes.count).to eq(1)
    end
  end

  describe "picking up an inline successor" do
    include InlineRunHandlers

    let(:current_step) { workflow.steps.create!(kind: "prepare", position: 98) }
    let(:successor_step) { workflow.steps.create!(kind: "grader_fanout", position: 99) }
    let(:current_run) { current_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind) }

    before do
      current_step.update!(next_step_id: successor_step.id)
      current_run
      clear_enqueued_jobs
    end

    it "takes a queued successor this perform kept off the queue" do
      successor = nil
      executed = drive_inline(current_run, successor_kind: successor_step.kind) do
        successor = successor_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
      end

      expect(executed).to eq([ current_run.id, successor.id ])
      expect(RunJob).not_to have_been_enqueued.with(successor.id)
    end

    it "leaves a queued successor it does not hold to its own queue entry or holder" do
      held = foreign = nil
      executed = drive_inline(current_run, successor_kind: successor_step.kind) do
        held = successor_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
        foreign = successor_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
        foreign.reenqueue!
      end

      expect(executed).to eq([ current_run.id, held.id ])
      expect(foreign.reload).to be_queued
      expect(RunJob).to have_been_enqueued.with(foreign.id).once
      expect(RunJob).not_to have_been_enqueued.with(held.id)
    end

    it "does not claim a queued successor when this perform holds no Runs" do
      foreign = successor_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind)
      clear_enqueued_jobs

      expect(drive_inline(current_run, successor_kind: successor_step.kind) { }).to eq([ current_run.id ])
      expect(foreign.reload).to be_queued
      expect(RunJob).not_to have_been_enqueued
    end
  end
end
