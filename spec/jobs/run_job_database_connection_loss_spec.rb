require "rails_helper"

# A worker that loses its database connection -- restarting under the Run
# (an update's SIGTERM, an operator restart), a network drop, a database
# failover -- was recorded as the step failing. Production: a macOS worker
# lost MySQL while claiming a queued format step, eleven seconds before it
# restarted, and the Run failed as a "timeout" (the only timing text was an
# earlier no-capable-worker hold quoting a timed-out environment check). The
# claim had rolled back with the connection; nothing had run.
RSpec.describe RunJob, "when the worker loses its database connection" do
  include ActiveJob::TestHelper

  let(:job) do
    Factories.job_with_run(
      state: "running",
      workflow_attrs: { state: "running" },
      step_attrs: { kind: "format" }
    )
  end
  let(:workflow) { job.workflows.first }
  let(:step) { workflow.steps.first }
  let(:run) { step.runs.first }
  let(:lost_connection) do
    ActiveRecord::ConnectionFailed.new("Mysql2::Error::ConnectionError: Lost connection to MySQL server during query")
  end

  before do
    # Deliver straight to the claim: the gates before it are not under test.
    allow_any_instance_of(described_class).to receive(:defer_for_missing_workspace?).and_return(false)
    allow_any_instance_of(described_class).to receive(:defer_for_host_admission?).and_return(false)
    allow_any_instance_of(described_class).to receive(:record_mutable_workspace_identity!)
  end

  context "before the Run was claimed" do
    before do
      error = lost_connection
      allow(Lineage).to receive(:lock!).and_wrap_original do |original, *args, &block|
        raise error if args.first.is_a?(Run)

        original.call(*args, &block)
      end
    end

    # "MySQL server has gone away" is also what MySQL answers, every time, to
    # a write larger than max_allowed_packet. Redelivery had no bound, so a Run
    # whose pre-claim write was too large went round every fifteen seconds
    # forever, never failing and never reported (F163).
    it "stops redelivering after a bounded number of attempts and fails the Run instead" do
      allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
      cap = described_class::CONNECTION_LOSS_REDELIVERY_LIMIT

      cap.times do
        expect { described_class.perform_now(run.id) }.to have_enqueued_job(described_class).with(run.id)
      end
      clear_enqueued_jobs

      expect { described_class.perform_now(run.id) rescue nil }.not_to have_enqueued_job(described_class).with(run.id)
      expect(JobLog.where(run: run).pluck(:chunk).join("\n")).to include("redelivered #{cap} times")
    end

    it "delivers the still-queued Run again instead of failing it" do
      expect {
        described_class.perform_now(run.id)
      }.to have_enqueued_job(described_class).with(run.id)

      expect(run.reload).to be_queued
      expect(run.run_diagnostic).to be_nil
      expect(run.run_failure_classification).to be_nil
      expect(step.reload).to be_queued
      expect(workflow.reload).to be_running
      expect(workflow.failure_count).to eq(0)
      expect(job.reload).to be_running
      logs = JobLog.where(run: run).pluck(:chunk).join("\n")
      expect(logs).to include("lost its database connection before format started")
      expect(logs).not_to include("FAIL:")
    end

    it "leaves the Run queued and raises the original error when the database is still unreachable" do
      allow(Run).to receive(:where).and_call_original
      allow(Run).to receive(:where).with(id: run.id).and_raise(lost_connection)

      expect { described_class.perform_now(run.id) }.to raise_error(ActiveRecord::ConnectionFailed)

      expect(Run.find(run.id)).to be_queued
      expect(RunDiagnostic.where(run_id: run.id)).to be_empty
    end
  end

  context "while the Run was running" do
    before do
      error = lost_connection
      handler = Class.new do
        define_method(:initialize) { |_run| }
        define_method(:call) { raise error }
      end
      allow(Steps).to receive(:handler_for).and_call_original
      allow(Steps).to receive(:handler_for).with("format").and_return(handler)
      # The Workflow has failed enough Runs that one more counted failure
      # reaches the limit, as a long-retried Workflow had in production.
      workflow.update_columns(failure_count: AppSetting.max_job_failures + 5)
    end

    it "records a lost worker and retries the step in place without failing the Workflow" do
      expect { described_class.perform_now(run.id) }.to raise_error(ActiveRecord::ConnectionFailed)

      run.reload
      expect(run).to be_failed
      expect(run.agent_outcome).to eq("worker_died")
      expect(run.run_failure_classification).to have_attributes(classification: "worker_died", retryable: true)
      expect(AutoRetryAttempt.pending.where(run: run, failure_classification: "worker_died")).to exist
      expect(step.reload).to be_running
      expect(workflow.reload).to be_running
      expect(workflow.failure_count).to eq(AppSetting.max_job_failures + 5)
      expect(job.reload).not_to be_failed
    end
  end
end
