require "rails_helper"

# Regression: a security review whose Codex reviewer ended it without a
# verdict was rerun at once on Codex -- the immediate rerun goes through
# StepDispatcher, which the failed-step retry's failover never reached -- and
# the second miss failed the Workflow although the review's routing named
# Claude first.
RSpec.describe ReviewDeclineFailover do
  let(:job) { Factories.job_record(state: "running") }
  let(:owner) { job.owner_user || job.user }
  let(:workflow) { Workflow.create!(job:, trigger_kind: "initial", agent_provider: "codex").tap { _1.update_columns(state: "running") } }
  let(:review) { Step.create!(workflow:, kind: "security_review", position: 3, state: "queued") }
  let(:claude_state) { { provider: "claude", state: "available", usage: { remaining_percent: 4.0 } } }

  before do
    owner.update!(claude_oauth_token: "oat-test", codex_auth_mode: "api_key", codex_api_key: "sk-test",
      provider_availability_pause_thresholds: { "claude" => 10 })
    ProviderRoutingRule.create!(
      scope_type: "user", scope_id: owner.id, trigger: { type: "step", kind: "security_review" },
      action: { type: "route", strategy: "fallback_order", candidates: [ { provider: "claude" }, { provider: "codex" } ] }
    )
    allow(AgentProviders::Claude).to receive(:refresh_stale_usage!)
    allow(AgentProviders::Codex).to receive(:refresh_stale_usage!)
    allow(App::ProviderAvailability).to receive(:for_user) do |_user, provider, **|
      provider == "claude" ? claude_state : { provider:, state: "available" }
    end
  end

  def fail_review_on!(provider, problem_code: Steps::AdversarialReview::MISSING_TOOL_CALL_PROBLEM_CODE)
    run = review.runs.create!(job:, trigger_kind: "initial", state: "failed", agent_provider: provider)
    run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", problem_code:)
  end

  it "reruns the review on the next routed provider, even one under its usage threshold" do
    fail_review_on!("codex")

    run = StepDispatcher.create_run_and_enqueue(review, workflow, check_phase_admission: false)

    expect(run).to have_attributes(agent_provider: "claude")
    expect(JobLog.where(run:).pluck(:chunk).join).to include("this retry runs on claude")
  end

  # Regression: the declined-provider query combined DISTINCT with the runs
  # association's ORDER BY created_at, which MySQL refuses (SQLite accepts
  # it), so every review dispatch and retry in production raised.
  it "never sends a DISTINCT query with an ORDER BY outside its select list" do
    fail_review_on!("codex")
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/SELECT DISTINCT/i) }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.selection(review, workflow)
    end

    expect(queries).not_to be_empty
    expect(queries).to all(satisfy("have no ORDER BY") { |sql| !sql.match?(/ORDER BY/i) })
  end

  it "keeps the provider after a failure of another kind" do
    fail_review_on!("codex", problem_code: "timeout")

    expect(StepDispatcher.create_run_and_enqueue(review, workflow, check_phase_admission: false))
      .to have_attributes(agent_provider: "codex")
  end

  context "when the next routed provider is actually unavailable" do
    let(:claude_state) { { provider: "claude", state: "rate_limited" } }

    it "keeps the provider" do
      fail_review_on!("codex")

      expect(StepDispatcher.create_run_and_enqueue(review, workflow, check_phase_admission: false))
        .to have_attributes(agent_provider: "codex")
    end
  end
end
