require "rails_helper"

RSpec.describe Workflows::AutoRetrySupersession do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job(user: user, repository: repository) }

  def workflow(state:, trigger_kind: "retry", created_at:, finished_at: nil)
    Workflow.create!(job: job, user: user, trigger_kind: trigger_kind, state: state,
      created_at: created_at, finished_at: finished_at)
  end

  def attempt_for(source)
    AutoRetryAttempt.create!(job: job, workflow: source, agent_provider: "claude",
      failure_classification: "worker_died", retry_kind: "retry_workflow",
      attempt_number: 1, scheduled_at: Time.current)
  end

  # Regression: an older retry's failure stayed "still needing validation"
  # because the attempt that finished the Job was a checkpoint resume with no
  # grader step, so a retry_workflow for the older retry launched after the
  # Job was already implemented.
  describe ".superseded_by_later_job_attempt?" do
    let!(:source) { workflow(state: "failed", created_at: 3.hours.ago, finished_at: 2.hours.ago) }

    it "is true once a newer whole-Job attempt was launched after the source failed" do
      newer = workflow(state: "failed", created_at: 90.minutes.ago, finished_at: 30.minutes.ago)
      workflow(state: "succeeded", created_at: 20.minutes.ago, finished_at: 10.minutes.ago)

      expect(described_class.superseded_by_later_job_attempt?(source)).to be(true)
      expect(described_class.later_job_attempt_for(source)).to eq(newer)
      expect(described_class.superseded?(source)).to be(true)
    end

    it "is false when no newer attempt exists" do
      expect(described_class.superseded_by_later_job_attempt?(source)).to be(false)
    end

    it "does not count a newer attempt that was cancelled" do
      workflow(state: "cancelled", created_at: 90.minutes.ago, finished_at: 80.minutes.ago)

      expect(described_class.superseded_by_later_job_attempt?(source)).to be(false)
    end

    it "does not count a Workflow that is not a whole-Job attempt" do
      workflow(state: "succeeded", trigger_kind: "rebase", created_at: 90.minutes.ago, finished_at: 80.minutes.ago)

      expect(described_class.superseded_by_later_job_attempt?(source)).to be(false)
    end

    it "does not apply to a source that is not a whole-Job attempt" do
      source.update_columns(trigger_kind: "ci_failure")
      workflow(state: "failed", created_at: 90.minutes.ago, finished_at: 30.minutes.ago)

      expect(described_class.superseded_by_later_job_attempt?(source)).to be(false)
    end

    it "does not count the in-flight retry launched for this very source, until it finishes" do
      answer = workflow(state: "queued", created_at: 90.minutes.ago)
      answer.set_artifact!("auto_retry_attempt_id", attempt_for(source).id)

      expect(described_class.superseded?(source)).to be(false)

      answer.update_columns(state: "failed", finished_at: 10.minutes.ago)
      expect(described_class.superseded_by_later_job_attempt?(source)).to be(true)
    end

    it "counts an in-flight attempt that was launched for some other Workflow" do
      other_source = workflow(state: "failed", created_at: 100.minutes.ago, finished_at: 95.minutes.ago)
      newer = workflow(state: "running", created_at: 90.minutes.ago)
      newer.set_artifact!("auto_retry_attempt_id", attempt_for(other_source).id)

      expect(described_class.later_job_attempt_for(source)).to eq(other_source)
      other_source.update_columns(state: "cancelled")
      expect(described_class.later_job_attempt_for(source)).to eq(newer)
    end
  end
end
