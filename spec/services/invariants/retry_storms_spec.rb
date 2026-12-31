require "rails_helper"

RSpec.describe Invariants::RetryStorms do
  let_it_be(:job) { Factories.job_record(state: "landing") }

  # One failed attempt: a fresh Workflow whose `kind` step failed with the
  # given error, the way each automatic retry produces one.
  def failed_attempt(kind: "prepare", message:, classification: "timeout", retryable: true, at: Time.current)
    workflow = Workflow.create!(job: job, user: job.user, trigger_kind: "initial", state: "failed", finished_at: at)
    step = Step.create!(workflow: workflow, kind: kind, position: 0, state: "failed")
    run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "skipped")
    run.update_columns(state: "failed", finished_at: at)
    RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: message)
    record = RunFailureClassification.find_or_initialize_by(run_id: run.id)
    record.update!(classification: classification, retryable: retryable, confidence: 0.9, classified_at: at)
    run
  end

  def native_gem_failure(workflow_id)
    "prepare command failed (exit 5) in /var/lib/syrus/workflows/#{workflow_id}: bundle install -- mysql2 extconf.rb failed"
  end

  it "reports the same deterministic failure retried more than the limit inside the window" do
    runs = 6.times.map { |index| failed_attempt(message: native_gem_failure(1000 + index), at: index.minutes.ago) }

    violations = described_class.call(now: Time.current)

    expect(violations.size).to eq(1)
    storm = violations.first
    expect(storm.severity).to eq("critical")
    expect(storm.subject_id).to eq(job.id)
    expect(storm.details).to include("step_kind" => "prepare", "failures" => 6, "classification" => "timeout", "retryable" => true)
    expect(storm.affected_ids["run_ids"]).to match_array(runs.map(&:id))
    expect(storm.message).to include(job.slug, "prepare", "6")
  end

  it "does not report failures at or under the limit" do
    5.times { |index| failed_attempt(message: native_gem_failure(index)) }

    expect(described_class.call(now: Time.current)).to be_empty
    expect(described_class.call(now: Time.current, max_failures: 4).size).to eq(1)
  end

  it "does not count failures outside the window" do
    3.times { |index| failed_attempt(message: native_gem_failure(index)) }
    3.times { |index| failed_attempt(message: native_gem_failure(index), at: 2.hours.ago) }

    expect(described_class.call(now: Time.current)).to be_empty
  end

  it "keeps different failures apart" do
    3.times { |index| failed_attempt(message: native_gem_failure(index)) }
    3.times { failed_attempt(message: "network unreachable", classification: "network_error") }

    expect(described_class.call(now: Time.current)).to be_empty
  end

  it "counts one error together when the classifier labels it differently from run to run" do
    3.times { |index| failed_attempt(message: native_gem_failure(index), classification: "provider_transient") }
    3.times { |index| failed_attempt(message: native_gem_failure(index), classification: "timeout") }

    storm = described_class.call(now: Time.current).sole

    expect(storm.details).to include("failures" => 6, "classifications" => { "provider_transient" => 3, "timeout" => 3 }, "retryable" => true)
  end

  it "keeps different step kinds apart" do
    3.times { |index| failed_attempt(message: native_gem_failure(index)) }
    3.times { |index| failed_attempt(kind: "implement", message: native_gem_failure(index)) }

    expect(described_class.call(now: Time.current)).to be_empty
  end

  # Regression: every shard of one grader round that failed was counted as a
  # retry, because the shard name ("rspec-ci-3-of-8") differs only in digits
  # the fingerprint masks -- six shards failing once raised a storm.
  it "counts the parallel shards of one grader round as one attempt" do
    workflow = Workflow.create!(job: job, user: job.user, trigger_kind: "merge_train_validation", state: "failed", finished_at: Time.current)
    8.times do |index|
      step = Step.create!(workflow: workflow, kind: "grader", position: index, state: "failed")
      run = Run.create!(job: job, step: step, trigger_kind: "merge_train_validation", state: "skipped")
      run.update_columns(state: "failed", finished_at: index.minutes.ago)
      RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: "grader rspec-ci-#{index + 1}-of-8 failed (exit 1)")
      RunFailureClassification.find_or_initialize_by(run_id: run.id).update!(classification: "grader_failure", retryable: false, confidence: 0.9, classified_at: Time.current)
    end

    expect(described_class.call(now: Time.current)).to be_empty
  end

  it "counts reruns of one step as attempts" do
    workflow = Workflow.create!(job: job, user: job.user, trigger_kind: "initial", state: "failed", finished_at: Time.current)
    step = Step.create!(workflow: workflow, kind: "landing_fix", position: 0, state: "failed")
    6.times do |index|
      run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "skipped")
      run.update_columns(state: "failed", finished_at: index.minutes.ago)
      RunDiagnostic.create!(run: run, error_class: "RuntimeError", error_message: "landing fix failed")
    end

    expect(described_class.call(now: Time.current).sole.details).to include("failures" => 6)
  end

  it "is only a warning when the failure is already classified as not retryable" do
    6.times { |index| failed_attempt(message: native_gem_failure(index), classification: "application_error", retryable: false) }

    expect(described_class.call(now: Time.current).map(&:severity)).to eq([ "warning" ])
  end
  describe "external outages" do
    def outage_failure(at: Time.current)
      failed_attempt(kind: "pr_open", classification: "github_api_transient",
                     message: "POST https://api.github.com/repos/acme/widgets/pulls: 502 - Server Error", at: at)
    end

    # An outage repeats identically by nature and is retried on a time-based
    # backoff (Runs::RepeatedFailure.outage_retry_window_open?): that is not a
    # storm, even well past max_failures.
    it "does not report an outage retried on its backoff" do
      12.times { |index| outage_failure(at: (index * 4).minutes.ago) }

      expect(described_class.call(now: Time.current)).to be_empty
    end

    it "reports an outage failing more often than the policy can retry it" do
      31.times { |index| outage_failure(at: index.minutes.ago) }

      expect(described_class.call(now: Time.current).sole.details).to include("classification" => "github_api_transient", "failures" => 31)
    end

    it "reports outage retries that are still arriving past the outage horizon" do
      6.times { |index| outage_failure(at: (index * 5).minutes.ago) }
      outage_failure(at: 2.5.hours.ago)

      expect(described_class.call(now: Time.current).size).to eq(1)
      expect(described_class.call(now: Time.current, outage_horizon: 3.hours)).to be_empty
    end

    it "still reports a mix of outage and deterministic labels for one error" do
      3.times { outage_failure }
      3.times { failed_attempt(kind: "pr_open", classification: "timeout",
                               message: "POST https://api.github.com/repos/acme/widgets/pulls: 502 - Server Error") }

      expect(described_class.call(now: Time.current).size).to eq(1)
    end
  end
end
