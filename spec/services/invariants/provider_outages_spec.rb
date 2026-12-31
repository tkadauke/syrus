require "rails_helper"

RSpec.describe Invariants::ProviderOutages do
  let_it_be(:job) { Factories.job_record(state: "running") }

  def agent_run(provider:, state:, at:, kind: "implement", problem_code: nil, classification: nil, run_job: job)
    workflow = Workflow.create!(job: run_job, user: run_job.user, trigger_kind: "initial", state: state, finished_at: at)
    step = Step.create!(workflow: workflow, kind: kind, position: 0, state: state)
    run = Run.create!(job: run_job, step: step, trigger_kind: "initial", state: "skipped")
    run.update_columns(state: state, finished_at: at, agent_provider: provider)
    if state == "failed"
      RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: "agent reported failure", problem_code: problem_code)
      record = RunFailureClassification.find_or_initialize_by(run_id: run.id)
      record.update!(classification: classification || problem_code || "application_error", retryable: false, confidence: 1.0, classified_at: at)
    end
    run
  end

  # Regression: a provider failed every agent step for weeks on the one Job
  # that used it -- below the circuit breaker's several-unrelated-Jobs bar --
  # because its agent process could not start.
  it "reports a provider whose agent keeps failing to start, even on one Job" do
    agent_run(provider: "muse", state: "succeeded", at: 3.days.ago)
    runs = [ 2.hours.ago, 1.hour.ago ].map { |at| agent_run(provider: "muse", state: "failed", at: at, problem_code: "agent_start_failed") }

    violations = described_class.call(now: Time.current)

    expect(violations.size).to eq(1)
    outage = violations.first
    expect(outage.severity).to eq("critical")
    expect(outage.discriminator).to eq("muse")
    expect(outage.details).to include("provider" => "muse", "failures" => 2, "start_failures" => 2, "job_count" => 1)
    expect(outage.affected_ids["run_ids"]).to match_array(runs.map(&:id))
    expect(outage.message).to include("muse", "2")
  end

  it "reports a long run of failures with no success in between" do
    5.times { |index| agent_run(provider: "agy", state: "failed", at: (2 + index).hours.ago) }

    expect(described_class.call(now: Time.current).map(&:discriminator)).to eq([ "agy" ])
  end

  it "ignores a short burst of failures on a busy provider" do
    5.times { |index| agent_run(provider: "codex", state: "failed", at: (index + 1).minutes.ago) }

    expect(described_class.call(now: Time.current)).to be_empty
  end

  it "clears once the provider succeeds again" do
    2.times { |index| agent_run(provider: "muse", state: "failed", at: (index + 2).hours.ago, problem_code: "agent_start_failed") }
    agent_run(provider: "muse", state: "succeeded", at: 10.minutes.ago)

    expect(described_class.call(now: Time.current)).to be_empty
  end

  it "does not count usage or rate limits, or failures of non-agent steps" do
    6.times { |index| agent_run(provider: "codex", state: "failed", at: (index + 2).hours.ago, problem_code: "provider_usage_limit") }
    6.times { |index| agent_run(provider: "claude", state: "failed", at: (index + 2).hours.ago, kind: "prepare") }

    expect(described_class.call(now: Time.current)).to be_empty
  end

  it "keeps providers apart and respects the evaluation scope" do
    other = Factories.job_record(state: "running")
    2.times { |index| agent_run(provider: "muse", state: "failed", at: (index + 2).hours.ago, problem_code: "agent_start_failed", run_job: other) }

    expect(described_class.call(now: Time.current).map(&:discriminator)).to eq([ "muse" ])
    expect(described_class.call(now: Time.current, scope: Invariants::Scope.for_jobs([ job.id ]))).to be_empty
  end
end
