require "rails_helper"

RSpec.describe Recovery::Matrix do
  subject(:matrix) { described_class.generate.fetch("matrix") }

  it "matches the checked-in golden matrix" do
    expect(described_class::FIXTURE_PATH.read).to eq(described_class.dump),
      "recovery policy answers changed; review the diff from bin/recovery-matrix --update"
  end

  it "covers every registered step kind and canonical failure code" do
    expect(matrix.keys).to eq(Step::Kind.values.sort)
    expect(matrix.values).to all(satisfy { |rows| rows.keys == Problem::Kind.values.sort })
  end

  it "is read-only when the instance setting row does not exist" do
    AppSetting.delete_all

    expect { described_class.generate }.not_to change(AppSetting, :count)
  end

  it "pins the synthetic merge-train policy instead of reading the instance setting" do
    AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")

    answers = described_class.generate.fetch("matrix").fetch("implement").fetch("worker_died")

    expect(answers.fetch("landing_merge_train").fetch("merge_train_rung")).to eq("restart")
  end

  it "keeps restart-workflow consumers aligned with the recovery plan" do
    answers = matrix.fetch("implement").fetch("workspace_lost")

    expect(answers.fetch("recovery_decision").fetch("action")).to eq("fresh_implementation")
    expect(answers.fetch("retry_failed_step_enqueuer")).to include(
      "action" => "restart_workflow", "source" => "step_declaration"
    )
    expect(answers.fetch("auto_retry_job").fetch("action")).to eq("retry_workflow")
    expect(answers.fetch("repair_planner")).to eq("action" => "retry_workflow", "automatic" => true)
    expect(answers.fetch("lifecycle_in_place_retry").fetch("scheduled")).to be(false)
  end

  it "keeps reviewer run-scope and provider refusal, auth, and usage answers reviewable" do
    reviewer = matrix.fetch("adversarial_review")

    expect(reviewer.fetch("worker_died").fetch("lifecycle_in_place_retry").fetch("scheduled")).to be(true)
    expect(reviewer.fetch("provider_content_refused").fetch("auto_retry_job").fetch("action"))
      .to eq("retry_failed_step_on_alternate_provider_fresh_session")
    expect(reviewer.fetch("provider_auth_expired").fetch("auto_retry_failure_classifier").fetch("retryable")).to be(true)
    expect(reviewer.fetch("provider_usage_limit").fetch("repair_planner").fetch("action"))
      .to eq("schedule_retry_after_rate_limit")
  end

  it "reflects the runtime exclusion for non-idempotent fanout retries" do
    %w[grader_fanout preflight_grader_fanout].each do |step_kind|
      %w[database_lock git_transport_transient worker_environment_missing].each do |failure_code|
        expect(matrix.dig(step_kind, failure_code, "lifecycle_in_place_retry", "scheduled"))
          .to be(false), "expected #{step_kind}/#{failure_code} not to retry in place"
      end
    end
  end
end
