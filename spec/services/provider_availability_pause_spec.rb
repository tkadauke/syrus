require "rails_helper"

RSpec.describe ProviderAvailabilityPause do
  # The pause protects the provider's usage. A non-agentic Step of a Workflow
  # that already started spends none of it; holding one stalled a merge
  # train's grader_collect for a day behind a low-usage pause.
  describe ".gates_step?" do
    let(:owner) { Factories.job }
    let(:fresh) { Workflow.create!(job: owner, trigger_kind: "initial") }

    def step_on(target, kind)
      Step.create!(workflow: target, kind: kind, position: target.steps.maximum(:position).to_i + 1)
    end

    it "exempts only a started workflow's non-agentic step" do
      collect = step_on(fresh, "grader_collect")
      implement = step_on(fresh, "implement")

      expect(described_class.gates_step?(collect)).to be(true)
      expect(described_class.gates_step?(implement)).to be(true)

      collect.runs.create!(job: owner, trigger_kind: "initial", state: "failed", finished_at: Time.current)

      expect(described_class.gates_step?(collect)).to be(false)
      expect(described_class.gates_step?(implement)).to be(true)
    end

    it "gates a step whose kind is no longer registered" do
      step = step_on(fresh, "grader_collect")
      step.runs.create!(job: owner, trigger_kind: "initial", state: "failed", finished_at: Time.current)
      step.update_columns(kind: "unregistered_plugin_kind")

      expect(described_class.gates_step?(step.reload)).to be(true)
    end
  end

  let_it_be(:user) { Factories.user(claude_oauth_token: "sk-ant-oat01-abc") }
  let_it_be(:job) { Factories.job(user: user, repository: Factories.repository(user: user)) }
  let(:workflow) { job.latest_workflow.tap { |w| w.update!(agent_provider: "claude") } }

  before do
    allow(App::ProviderAvailability).to receive(:for_user).and_call_original
    allow(ClaudeUsageProbe).to receive(:stale?).and_call_original
    allow(AgentProviders::Codex).to receive(:configured_for_user?).and_call_original
  end

  describe "#call for the claude provider" do
    it "refreshes a stale Claude usage probe before computing availability" do
      workflow # force Job/Workflow creation (which itself opportunistically probes) before stubbing
      account = workflow.provider_account
      allow(ClaudeUsageProbe).to receive(:stale?).with(user, provider_account: account, now: anything).and_return(true)
      allow(ClaudeUsageProbe).to receive(:refresh_for)

      described_class.call(workflow: workflow)

      expect(ClaudeUsageProbe).to have_received(:refresh_for).with(hash_including(user: user, provider_account: account)).at_least(:once)
    end

    it "does not refresh when the last Claude probe evidence is still fresh" do
      allow(ClaudeUsageProbe).to receive(:stale?).with(user, provider_account: kind_of(ProviderAccount), now: anything).and_return(false)
      allow(ClaudeUsageProbe).to receive(:refresh_for)

      described_class.call(workflow: workflow)

      expect(ClaudeUsageProbe).not_to have_received(:refresh_for)
    end

    it "does not probe when the user has no Claude OAuth token configured" do
      user.update!(claude_oauth_token: nil)
      allow(ClaudeUsageProbe).to receive(:refresh_for)

      described_class.call(workflow: workflow)

      expect(ClaudeUsageProbe).not_to have_received(:refresh_for)
    end

    it "never touches CodexUsageProbe while gating a Claude workflow" do
      allow(ClaudeUsageProbe).to receive(:stale?).and_return(false)
      allow(CodexUsageProbe).to receive(:refresh_for)

      described_class.call(workflow: workflow)

      expect(CodexUsageProbe).not_to have_received(:refresh_for)
    end

    it "pauses when provider availability reports a rate limit" do
      retry_at = 15.minutes.from_now
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", provider_account: workflow.provider_account, now: anything).and_return(
        {
          state: "rate_limited",
          open: true,
          retry_after: retry_at.iso8601,
          message: "Claude is rate-limited.",
          evidence: { current: { observed_at: 1.minute.ago.iso8601 } }
        }
      )

      decision = described_class.call(workflow: workflow)

      expect(decision).to be_pause
      expect(decision.reason).to eq("provider_rate_limited")
      expect(decision.retry_at.to_i).to eq(retry_at.to_i)
      expect(decision.details).to include(
        "provider" => "claude",
        "availability_state" => "rate_limited"
      )
    end

    it "still pauses on a rate limit when the user has disabled proactive pause for this provider and no ProviderRoutingRule is configured" do
      user.update!(provider_availability_pause_thresholds: { "claude" => 0 })
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", provider_account: workflow.provider_account, now: anything).and_return(
        { state: "rate_limited", open: true, retry_after: 15.minutes.from_now.iso8601 }
      )

      decision = described_class.call(workflow: workflow)

      expect(decision).to be_pause
      expect(decision.reason).to eq("provider_rate_limited")
    end

    it "still pauses on an exhausted/auth_error/open provider when pause opt-in is off and no ProviderRoutingRule is configured" do
      user.update!(provider_availability_pause_thresholds: { "claude" => 0 })
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", provider_account: workflow.provider_account, now: anything).and_return(
        { state: "auth_error", open: true }
      )

      decision = described_class.call(workflow: workflow)

      expect(decision).to be_pause
      expect(decision.reason).to eq("provider_auth_error")
    end

    it "selects the first configured failover provider that is available enough" do
      workflow.runs.delete_all
      user.update!(
        codex_auth_mode: "api_key",
        codex_api_key: "sk-test",
        provider_availability_pause_thresholds: { "claude" => 10, "codex" => 10 }
      )
      allow(AgentProviders::Codex).to receive(:configured_for_user?).with(user).and_return(true)
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: job.repository_id,
        task_key: workflow.trigger_kind,
        candidates: [
          { "provider" => "claude" },
          { "provider" => "codex" }
        ]
      )
      observed_at = 1.minute.ago
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", provider_account: workflow.provider_account, now: anything).and_return(
        {
          state: "open",
          open: true,
          retry_after: 10.minutes.from_now.iso8601,
          evidence: { current: { observed_at: observed_at.iso8601 } }
        }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(nil)

      decision = described_class.call(workflow: workflow)

      expect(decision).not_to be_pause
      expect(decision).to be_failover
      expect(decision.failover.artifact).to include(
        "original_provider" => "claude",
        "selected_provider" => "codex",
        "reason" => "provider_unavailable",
        "availability_state" => "open",
        "evidence_observed_at" => observed_at.iso8601,
        "automatic_failover" => true,
        "manual_override" => false
      )
    end

    it "selects a healthy sibling account before falling back to another provider" do
      workflow.runs.delete_all
      original_account = workflow.provider_account
      sibling = ProviderAccount.create!(
        user: user,
        provider_key: "claude",
        authentication_kind: "claude_oauth_token",
        credential_payload: { "claude_oauth_token" => "second-token" },
        position: 1
      )
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: job.repository_id,
        task_key: workflow.trigger_kind,
        candidates: [ { "provider" => "claude" }, { "provider" => "codex" } ]
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", provider_account: original_account, now: anything).and_return(
        { state: "open", open: true }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", provider_account: sibling, now: anything).and_return(
        { state: "available" }
      )

      decision = described_class.call(workflow: workflow)

      expect(decision).not_to be_pause
      expect(decision.failover.provider_account).to eq(sibling)
      expect(decision.failover.selected_provider).to eq("claude")
      expect(workflow.reload.provider_account).to eq(sibling)
    end

    it "uses structured step triggers when selecting failover" do
      workflow.runs.delete_all
      user.update!(
        codex_auth_mode: "api_key",
        codex_api_key: "sk-test",
        provider_availability_pause_thresholds: { "claude" => 10, "codex" => 10 }
      )
      allow(AgentProviders::Codex).to receive(:configured_for_user?).with(user).and_return(true)
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: job.repository_id,
        trigger: { type: "step", kind: "implement" },
        conditions: { workflow_trigger_kind: [ workflow.trigger_kind ] },
        action: {
          strategy: "fallback_order",
          candidates: [
            { "provider" => "claude" },
            { "provider" => "codex" }
          ]
        }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", provider_account: workflow.provider_account, now: anything).and_return(
        { state: "open", open: true, retry_after: 10.minutes.from_now.iso8601 }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(nil)

      decision = described_class.call(
        workflow: workflow,
        task_key: "implement",
        trigger: { type: "step", kind: "implement" },
        workflow_trigger_kind: workflow.trigger_kind
      )

      expect(decision).not_to be_pause
      expect(decision).to be_failover
      expect(decision.failover.selected_provider).to eq("codex")
    end

    it "does not select failover for a workflow that already has runs" do
      user.update!(
        codex_auth_mode: "api_key",
        codex_api_key: "sk-test",
        provider_availability_pause_thresholds: { "claude" => 10, "codex" => 10 }
      )
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: job.repository_id,
        task_key: workflow.trigger_kind,
        candidates: [
          { "provider" => "claude" },
          { "provider" => "codex" }
        ]
      )
      workflow.first_step.runs.create!(job: job, user: user, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", provider_account: workflow.provider_account, now: anything).and_return(
        { state: "open", open: true, retry_after: 10.minutes.from_now.iso8601 }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(nil)

      decision = described_class.call(workflow: workflow)

      expect(decision).to be_pause
      expect(decision).not_to be_failover
      expect(App::ProviderAvailability).not_to have_received(:for_user).with(user, "codex", now: anything)
    end

    # Regression: a started workflow's agentic step was held behind its
    # provider's low-usage pause although the owner's routing rules send work
    # to another, available provider while that one is low.
    describe ".for_step on a started workflow" do
      let(:step) { Step.create!(workflow: workflow, kind: "landing_fix", position: workflow.steps.maximum(:position).to_i + 1) }

      before do
        user.update!(codex_auth_mode: "api_key", codex_api_key: "sk-test", provider_availability_pause_thresholds: { "claude" => 10 })
        workflow.first_step.runs.create!(job: job, user: user, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
        allow(AgentProviders::Claude).to receive(:refresh_stale_usage!)
        allow(AgentProviders::Codex).to receive(:refresh_stale_usage!)
        allow(App::ProviderAvailability).to receive(:for_user) do |_user, provider, **|
          if provider == "claude"
            { provider: "claude", state: "available", usage: { remaining_percent: 4.0 } }
          else
            { provider: provider, state: "available" }
          end
        end
      end

      def route!(*providers)
        ProviderRoutingRule.create!(
          scope_type: "user", scope_id: user.id, trigger: { type: "default" },
          action: { type: "route", strategy: "fallback_order", candidates: providers.map { |provider| { provider: provider } } }
        )
      end

      it "fails the step over to the available provider routing names, without repinning the workflow" do
        route!("claude", "codex")

        decision = described_class.for_step(step)

        expect(decision).not_to be_pause
        expect(decision.step_failover_candidate.provider).to eq("codex")
        expect(decision).not_to be_workflow_failover
        expect(described_class.holds_step?(step)).to be(false)
        expect(workflow.reload.agent_provider).to eq("claude")
      end

      it "still pauses under single-provider routing, without a step, or after an explicit provider choice" do
        route!("claude")
        expect(described_class.for_step(step)).to be_pause
        expect(described_class.holds_step?(step)).to be(true)

        ProviderRoutingRule.delete_all
        route!("claude", "codex")
        expect(described_class.call(workflow: workflow)).to be_pause

        workflow.update!(artifacts: workflow.artifacts.to_h.merge("agent_provider_selection" => "explicit"))
        expect(described_class.for_step(step)).to be_pause
      end

      # Regression: a review panel's member Step was judged by the Workflow's
      # provider and, with that provider under its pause threshold, asked the
      # single-provider selector for a failover. A panel route has none, so
      # the selector raised, the dispatcher's handoff died with it, and the
      # member sat queued with no Run.
      describe "for a review panel member" do
        before do
          ProviderRoutingRule.create!(
            scope_type: "repository", scope_id: job.repository_id,
            trigger: { type: "step", kind: "adversarial_review" },
            action: {
              strategy: "panel", candidates: [ { provider: "claude" }, { provider: "codex" } ],
              consensus: "majority", on_unavailable: "drop", min_members: 1
            }
          )
        end

        def member_on(provider)
          Step.create!(
            workflow: workflow, kind: "adversarial_review", position: workflow.steps.maximum(:position).to_i + 1,
            details: { "panel_member" => true, "panel_id" => "routing-rule-1", "provider" => provider }
          )
        end

        it "holds a member whose own provider is under its pause threshold" do
          member = member_on("claude")

          decision = described_class.for_step(member)

          expect(decision).to have_attributes(pause?: true, provider: "claude", reason: "provider_usage_low")
          expect(decision).not_to be_failover
        end

        it "judges a member by its own provider, not the workflow's" do
          member = member_on("codex")

          decision = described_class.for_step(member)

          expect(decision).to have_attributes(pause?: false, provider: "codex")
        end
      end
    end

    it "does not pause a healthy account when a sibling account is exhausted" do
      first = workflow.provider_account
      second = ProviderAccount.create!(
        user: user,
        provider_key: "claude",
        authentication_kind: "claude_oauth_token",
        credential_payload: { "claude_oauth_token" => "second-token" },
        position: 1
      )
      workflow.update!(provider_account: second)
      ProviderAvailabilityEvidence.create!(
        user: user,
        provider: "claude",
        account_id: first.public_id,
        status: "exhausted",
        source: "usage_probe",
        observed_at: Time.current,
        details: { "snapshot" => { "remaining_percent" => 0 } }
      )
      allow(ClaudeUsageProbe).to receive(:stale?).with(user, provider_account: second, now: anything).and_return(false)

      decision = described_class.call(workflow: workflow)

      expect(decision).not_to be_pause
    end
  end
end
