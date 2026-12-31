require "rails_helper"

RSpec.describe ProviderRouting::AvailabilitySelector do
  let(:user) { Factories.user(claude_oauth_token: "oat-test", codex_api_key: "sk-test") }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(repository: repository, user: user, job_provider_setting: "default") }

  before do
    Factories.user(admin: true)
    allow(App::ProviderAvailability).to receive(:for_user).and_call_original
  end

  def call(task_key: "initial")
    described_class.call(job: job, task_key: task_key)
  end

  describe "#call" do
    it "refuses to collapse a panel into the ordinary fallback selection path" do
      ProviderRoutingRule.create!(
        scope_type: "repository", scope_id: repository.id,
        trigger: { type: "step", kind: "security_review" },
        action: {
          strategy: "panel", candidates: [ { provider: "claude" }, { provider: "codex" } ],
          consensus: "majority", on_unavailable: "drop", min_members: 1
        }
      )
      allow(App::ProviderAvailability).to receive(:for_user)

      expect {
        described_class.call(job: job, task_key: "security_review")
      }.to raise_error(ProviderRouting::Resolver::PanelResolutionRequired)
      expect(App::ProviderAvailability).not_to have_received(:for_user)
    end

    it "reports availability for every panel member and applies drop policy" do
      ProviderRoutingRule.create!(
        scope_type: "repository", scope_id: repository.id,
        trigger: { type: "step", kind: "security_review" },
        action: {
          strategy: "panel", candidates: [ { provider: "claude" }, { provider: "codex" } ],
          consensus: "majority", on_unavailable: "drop", min_members: 1
        }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(state: "available")
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(state: "rate_limited")

      decision = described_class.panel(job: job, task_key: "security_review")

      expect(decision).to be_dropped
      expect(decision.available_members.pluck("provider")).to eq([ "claude" ])
      expect(decision.unavailable_members.pluck("provider")).to eq([ "codex" ])
      expect(decision.artifact).to include("consensus" => "majority", "disposition" => "drop")
    end

    it "reports hold or fail when unavailable panel members use those policies" do
      %w[hold fail].each do |policy|
        ProviderRoutingRule.delete_all
        ProviderRoutingRule.create!(
          scope_type: "repository", scope_id: repository.id,
          trigger: { type: "step", kind: "security_review" },
          action: {
            strategy: "panel", candidates: [ { provider: "claude" }, { provider: "codex" } ],
            consensus: "unanimous", on_unavailable: policy, min_members: 2
          }
        )
        allow(App::ProviderAvailability).to receive(:for_user).and_return(state: "rate_limited")

        decision = described_class.panel(job: job, task_key: "security_review")

        expect(decision.disposition).to eq(policy)
      end
    end

    it "keeps drop disposition below min_members so consensus can return skipped" do
      ProviderRoutingRule.create!(
        scope_type: "repository", scope_id: repository.id,
        trigger: { type: "step", kind: "security_review" },
        action: {
          strategy: "panel", candidates: [ { provider: "claude" }, { provider: "codex" } ],
          consensus: "unanimous", on_unavailable: "drop", min_members: 2
        }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(state: "available")
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(state: "rate_limited")

      decision = described_class.panel(job: job, task_key: "security_review")

      expect(decision).to be_dropped
      result = ProviderRouting::PanelConsensus.call(member_verdicts: [ "approved" ], consensus: decision.consensus, min_members: decision.min_members)
      expect(result.verdict).to eq("skipped")
    end

    it "preserves a terminal hold as a non-failure decision without selecting a fallback" do
      rule = ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        task_key: "initial",
        action: { type: "hold", reason: "Await operator approval" },
        candidates: []
      )
      allow(App::ProviderAvailability).to receive(:for_user)

      decision = call

      expect(decision).to be_held
      expect(decision).not_to be_exhausted
      expect(decision.candidate).to be_nil
      expect(decision.artifact).to include(
        "held" => true,
        "routing_resolution" => include(
          "matched_rule" => include("id" => rule.id),
          "decision" => include("status" => "held", "failure" => false)
        )
      )
      expect(App::ProviderAvailability).not_to have_received(:for_user)
    end

    it "selects an available candidate without an account when the user has no enabled provider accounts" do
      allow_any_instance_of(User).to receive(:enabled_provider_accounts).and_return(ProviderAccount.none)
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(
        { state: "available" }
      )

      decision = described_class.call(job: job, task_key: "initial")

      expect(decision.candidate.provider).to eq("claude")
      expect(decision.candidate.account_id).to be_nil
      expect(decision.provider_account).to be_nil
      expect(decision).not_to be_exhausted
    end

    it "flags a sole candidate as exhausted when it is actively rate-limited, even though pause opt-in is off and no ProviderRoutingRule is configured" do
      user.update!(provider_availability_pause_thresholds: { "claude" => 0 })
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(
        { state: "rate_limited", open: true }
      )

      decision = call

      expect(decision.candidate.provider).to eq("claude")
      expect(decision).to be_exhausted
      expect(decision.artifact).to include("candidate_availability_state" => "rate_limited")
    end

    it "does not flag a sole candidate as exhausted when it actually reports available" do
      user.update!(provider_availability_pause_thresholds: { "claude" => 0 })
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(
        { state: "available" }
      )

      decision = call

      expect(decision.candidate.provider).to eq("claude")
      expect(decision).not_to be_exhausted
    end

    # Every Workflow start makes this selection several times, and each one
    # both resolved the routing rules and separately asked whether any rule is
    # configured -- reading every scope's rules twice.
    it "reads each scope's routing rules once while keeping a current candidate no rule overrides" do
      provider = job.workflow_agent_provider
      allow(App::ProviderAvailability).to receive(:for_user).with(user, provider, now: anything).and_return(
        { state: "available" }
      )
      rule_reads = []
      counter = lambda do |_name, _started, _finished, _id, payload|
        rule_reads << payload[:sql] if payload[:sql].to_s.match?(/FROM [`"]provider_routing_rules[`"]/i) && !payload[:cached]
      end

      decision = ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        described_class.call(job: job, task_key: "initial", original_candidate: described_class.candidate(provider: provider))
      end

      expect(decision.candidate.provider).to eq(provider)
      expect(rule_reads.size).to eq(3), "read routing rules #{rule_reads.size} times for the job, repository and user scopes:\n#{rule_reads.join("\n")}"
    end

    # Production: grader fan-out admission raised NoMethodError (public_id
    # for nil) on every attempt and stopped creating grader Runs.
    it "selects an available provider that has no enabled account rows without raising" do
      user.provider_accounts.where(provider_key: "claude").update_all(enabled: false)
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(
        { state: "available" }
      )

      decision = call

      expect(decision.candidate.provider).to eq("claude")
      expect(decision.candidate.account_id).to be_nil
      expect(decision.provider_account).to be_nil
      expect(decision).not_to be_exhausted
    end

    it "fails over to a healthy candidate ahead of one that is actively erroring, regardless of per-provider pause opt-in" do
      user.update!(provider_availability_pause_thresholds: { "claude" => 0, "codex" => 0 })
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        task_key: "initial",
        candidates: [ { "provider" => "claude" }, { "provider" => "codex" } ]
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(
        { state: "auth_error", open: true }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(nil)

      decision = described_class.call(
        job: job,
        task_key: "initial",
        original_candidate: described_class.candidate(provider: "claude")
      )

      expect(decision.candidate.provider).to eq("codex")
      expect(decision).to be_failover
      expect(decision).not_to be_exhausted
      expect(decision.artifact).to include(
        "decision_mode" => "availability_failover",
        "automatic_failover" => true,
        "unavailable" => include("provider" => "claude", "state" => "auth_error")
      )
    end

    it "preserves unavailability semantics when reordered candidates are exhausted" do
      user.update!(provider_availability_pause_thresholds: { "claude" => 0, "codex" => 0 })
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        task_key: "initial",
        candidates: [ { provider: "claude" }, { provider: "codex" } ]
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(
        { state: "auth_error", reason: "token_expired", open: true }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(
        { state: "rate_limited", reason: "usage_limit", open: true }
      )

      decision = described_class.call(
        job: job,
        task_key: "initial",
        original_candidate: described_class.candidate(provider: "codex")
      )

      expect(decision.candidate.provider).to eq("claude")
      expect(decision).to be_exhausted
      expect(decision.artifact).to include(
        "decision_mode" => "availability_failover",
        "automatic_failover" => true,
        "availability_state" => "auth_error",
        "candidate_availability_state" => "auth_error",
        "unavailable" => include("provider" => "claude", "state" => "auth_error", "reason" => "token_expired")
      )
    end

    it "records a usage-threshold rule selecting a different healthy provider as policy routing" do
      rule = ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        task_key: "initial",
        conditions: { usage: { provider: "codex", remaining_percent_less_than: 25 } },
        candidates: [ { provider: "claude" } ]
      )
      allow(App::ProviderAvailability).to receive(:for_user).and_return(
        state: "available", usage: { remaining_percent: 22, observed_at: Time.current.iso8601 }
      )

      decision = described_class.call(
        job: job,
        task_key: "initial",
        original_candidate: described_class.candidate(provider: "codex")
      )

      expect(decision.candidate.provider).to eq("claude")
      expect(decision.artifact).to include(
        "decision_mode" => "policy_routing",
        "automatic_failover" => false,
        "availability_state" => "available",
        "routing_resolution" => include(
          "matched_rule" => include("id" => rule.id),
          "condition_results" => include("conditions" => include("usage" => include("matched" => true)))
        )
      )
      expect(decision.artifact["unavailable"]).to be_nil
    end

    # Mirrors a real incident: the provider kept refusing the only model it
    # was configured with, on a healthy account, while the other candidate
    # had a working credential and a 100% success rate. Nothing failed over,
    # because a permanent refusal produced no availability state at all.
    it "fails over away from a provider that is refusing its model" do
      user.update!(provider_availability_pause_thresholds: { "claude" => 0, "codex" => 0 })
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        task_key: "initial",
        candidates: [ { "provider" => "codex" }, { "provider" => "claude" } ]
      )
      # No `open` key on purpose: `open: true` short-circuits the check
      # before the state is consulted, so a payload carrying only the state
      # is what actually exercises the state list.
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(
        { state: "model_unsupported" }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(nil)

      decision = described_class.call(
        job: job,
        task_key: "initial",
        original_candidate: described_class.candidate(provider: "codex")
      )

      expect(decision.candidate.provider).to eq("claude")
      expect(decision).to be_failover
      expect(decision).not_to be_exhausted
    end

    it "reports exhausted rather than failing over when the only candidate is refusing its model" do
      user.update!(provider_availability_pause_thresholds: { "codex" => 0 })
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        task_key: "initial",
        candidates: [ { "provider" => "codex" } ]
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(
        { state: "model_unsupported" }
      )

      decision = described_class.call(
        job: job,
        task_key: "initial",
        original_candidate: described_class.candidate(provider: "codex")
      )

      expect(decision).to be_exhausted
    end

    it "fails over before checking availability when the preferred candidate has no configured credentials" do
      user.update!(codex_api_key: nil, provider_availability_pause_thresholds: { "codex" => 0, "claude" => 0 })
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        task_key: "initial",
        candidates: [ { "provider" => "codex" }, { "provider" => "claude" } ]
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(
        { state: "available" }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(
        { state: "available" }
      )

      decision = described_class.call(
        job: job,
        task_key: "initial",
        original_candidate: described_class.candidate(provider: "codex")
      )

      expect(decision.candidate.provider).to eq("claude")
      expect(decision).to be_failover
      expect(decision).not_to be_exhausted
      expect(App::ProviderAvailability).not_to have_received(:for_user).with(user, "codex", now: anything)
    end

    it "passes structured step triggers to the resolver" do
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        trigger: { type: "step", kind: "implement" },
        conditions: { workflow_trigger_kind: [ "initial" ] },
        action: { strategy: "fallback_order", candidates: [ { provider: "codex" } ] }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(
        { state: "available" }
      )

      decision = described_class.call(
        job: job,
        task_key: "implement",
        trigger: { type: "step", kind: "implement" },
        workflow_trigger_kind: "initial"
      )

      expect(decision.candidate.provider).to eq("codex")
    end

    it "includes the resolver explanation in the routing artifact" do
      rule = ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: repository.id,
        trigger: { type: "step", kind: "implement" },
        conditions: { workflow_trigger_kind: [ "initial" ] },
        action: { strategy: "fallback_order", candidates: [ { provider: "codex" } ] }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(user, "codex", now: anything).and_return(
        { state: "available" }
      )

      decision = described_class.call(
        job: job,
        task_key: "implement",
        trigger: { type: "step", kind: "implement" },
        workflow_trigger_kind: "initial"
      )

      expect(decision.artifact).to include(
        "routing_resolution" => include(
          "source_scope" => "repository",
          "matched_rule" => include("id" => rule.id),
          "condition_results" => include(
            "matched" => true,
            "conditions" => include("workflow_trigger_kind" => include("matched" => true))
          ),
          "final_action" => include("candidates" => [ { "provider" => "codex" } ])
        )
      )
    end

    it "marks an uncredentialed sole candidate exhausted with auth-error availability" do
      user.update!(codex_api_key: nil, agent_provider: "codex", provider_availability_pause_thresholds: { "codex" => 0 })
      expect(App::ProviderAvailability).not_to receive(:for_user)

      decision = call

      expect(decision.candidate.provider).to eq("codex")
      expect(decision).to be_exhausted
      expect(decision.artifact).to include(
        "candidate_availability_state" => "auth_error",
        "unavailable" => include(
          "provider" => "codex",
          "reason" => "provider_credentials_missing"
        )
      )
    end

    %w[open rate_limited exhausted auth_error].each do |state|
      it "treats state #{state.inspect} as actively unavailable regardless of pause opt-in" do
        user.update!(provider_availability_pause_thresholds: { "claude" => 0 })
        allow(App::ProviderAvailability).to receive(:for_user).with(user, "claude", now: anything).and_return(
          { state: state }
        )

        expect(call).to be_exhausted
      end
    end

    it "keeps the candidate without raising when it is available but no provider account is enabled" do
      allow_any_instance_of(User).to receive(:enabled_provider_accounts).and_return(ProviderAccount.none)
      allow(App::ProviderAvailability).to receive(:for_user).and_return(state: "available")

      decision = nil
      expect { decision = call }.not_to raise_error

      expect(decision.provider_account).to be_nil
      expect(decision.candidate.account_id).to be_blank
      expect(decision.exhausted).to be(false)
    end

    it "selects and pins the least-pressured healthy account before the first Run" do
      first = user.default_provider_account("claude")
      second = ProviderAccount.create!(
        user: user, provider_key: "claude", position: 1, label: "spare",
        authentication_kind: first.authentication_kind,
        credential_payload: first.credential_payload,
        weight: 2
      )
      busy_job = Factories.job_record(repository: repository, user: user)
      Workflow.create!(job: busy_job, user: user, trigger_kind: "initial", agent_provider: "claude", provider_account: first, priority: "medium")
      workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", provider_account: first, priority: "medium")
      allow(App::ProviderAvailability).to receive(:for_user).and_return(state: "available", usage: { remaining_percent: 50 })

      decision = described_class.call(job: job, task_key: "initial", workflow: workflow)

      expect(decision.provider_account).to eq(second)
      expect(workflow.reload.provider_account).to eq(second)
      expect(decision.artifact.fetch("selected_account")).to eq(second.safe_reference.stringify_keys)
    end

    # NY36: the reservation's User lock is taken with NOWAIT, so it never
    # waits and cannot join a deadlock. When another reservation holds the row,
    # this one proceeds without the mutex and still picks the least-pressured
    # account from what it can see.
    it "takes the reservation lock without waiting" do
      workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude",
                                  provider_account: user.default_provider_account("claude"), priority: "medium")
      allow(App::ProviderAvailability).to receive(:for_user).and_return(state: "available", usage: { remaining_percent: 50 })
      allow(ProviderReservationLock).to receive(:lock).and_call_original

      described_class.call(job: job, task_key: "initial", workflow: workflow)

      expect(ProviderReservationLock).to have_received(:lock).with("FOR UPDATE NOWAIT")
    end

    # Regression: the reservation locked the user's own row and, inside a
    # caller's transaction, held it until that transaction committed -- tens
    # of seconds for a large proposal confirm. Every live-socket frame for the
    # user waited on that row, timed out, and disconnected the browser.
    it "never locks the user's row for the reservation" do
      workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude",
                                  provider_account: user.default_provider_account("claude"), priority: "medium")
      allow(App::ProviderAvailability).to receive(:for_user).and_return(state: "available", usage: { remaining_percent: 50 })
      allow(User).to receive(:lock).and_call_original

      described_class.call(job: job, task_key: "initial", workflow: workflow)

      expect(User).not_to have_received(:lock)
      expect(ProviderReservationLock.where(user_id: user.id).count).to eq(1)
    end

    it "still selects and pins an account when another reservation holds the mutex" do
      first = user.default_provider_account("claude")
      second = ProviderAccount.create!(
        user: user, provider_key: "claude", position: 1, label: "spare",
        authentication_kind: first.authentication_kind,
        credential_payload: first.credential_payload,
        weight: 2
      )
      busy_job = Factories.job_record(repository: repository, user: user)
      Workflow.create!(job: busy_job, user: user, trigger_kind: "initial", agent_provider: "claude", provider_account: first, priority: "medium")
      workflow = Workflow.create!(job: job, user: user, trigger_kind: "initial", agent_provider: "claude", provider_account: first, priority: "medium")
      allow(App::ProviderAvailability).to receive(:for_user).and_return(state: "available", usage: { remaining_percent: 50 })
      busy = ProviderReservationLock.none
      allow(busy).to receive(:find).and_raise(ActiveRecord::LockWaitTimeout, "NOWAIT is set")
      allow(ProviderReservationLock).to receive(:lock).and_call_original
      allow(ProviderReservationLock).to receive(:lock).with("FOR UPDATE NOWAIT").and_return(busy)

      decision = described_class.call(job: job, task_key: "initial", workflow: workflow)

      expect(decision.provider_account).to eq(second)
      expect(workflow.reload.provider_account).to eq(second)
    end

    it "honors an explicit account pin and does not fall back within that provider" do
      first = user.default_provider_account("claude")
      second = ProviderAccount.create!(
        user: user, provider_key: "claude", position: 1,
        authentication_kind: first.authentication_kind,
        credential_payload: first.credential_payload
      )
      ProviderRoutingRule.create!(
        scope_type: "repository", scope_id: repository.id, task_key: "initial",
        candidates: [ { "provider" => "claude", "account_id" => second.public_id } ]
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(
        user, "claude", provider_account: second, now: anything
      ).and_return(state: "rate_limited")

      decision = call

      expect(decision).to be_exhausted
      expect(decision.provider_account).to be_nil
    end

    it "uses fair weighted assignment history when usage is unavailable" do
      first = user.default_provider_account("claude")
      second = ProviderAccount.create!(
        user: user, provider_key: "claude", position: 1,
        authentication_kind: first.authentication_kind,
        credential_payload: first.credential_payload,
        weight: 2
      )
      prior_job = Factories.job_record(repository: repository, user: user)
      Workflow.create!(job: prior_job, user: user, trigger_kind: "initial", agent_provider: "claude", provider_account: first, priority: "medium", state: "succeeded")
      allow(App::ProviderAvailability).to receive(:for_user).and_return(state: "available")

      expect(call.provider_account).to eq(second)
    end

    it "falls back across providers when every account in the preferred pool is unavailable" do
      first = user.default_provider_account("claude")
      second = ProviderAccount.create!(
        user: user, provider_key: "claude", position: 1,
        authentication_kind: first.authentication_kind,
        credential_payload: first.credential_payload
      )
      ProviderRoutingRule.create!(
        scope_type: "repository", scope_id: repository.id, task_key: "initial",
        candidates: [ { "provider" => "claude" }, { "provider" => "codex" } ]
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(
        user, "claude", provider_account: first, now: anything
      ).and_return(state: "rate_limited")
      allow(App::ProviderAvailability).to receive(:for_user).with(
        user, "claude", provider_account: second, now: anything
      ).and_return(state: "exhausted")
      allow(App::ProviderAvailability).to receive(:for_user).with(
        user, "codex", now: anything
      ).and_return(state: "available")

      decision = described_class.call(
        job: job,
        task_key: "initial",
        original_candidate: described_class.candidate(provider: "claude")
      )

      expect(decision.candidate.provider).to eq("codex")
      expect(decision.provider_account).to eq(user.default_provider_account("codex"))
      expect(decision).to be_failover
    end

    it "recovers an explicitly pinned account after it is re-enabled" do
      first = user.default_provider_account("claude")
      pinned = ProviderAccount.create!(
        user: user, provider_key: "claude", position: 1, enabled: false,
        authentication_kind: first.authentication_kind,
        credential_payload: first.credential_payload
      )
      ProviderRoutingRule.create!(
        scope_type: "repository", scope_id: repository.id, task_key: "initial",
        candidates: [ { "provider" => "claude", "account_id" => pinned.public_id } ]
      )

      expect(call).to be_exhausted

      pinned.update!(enabled: true)
      allow(App::ProviderAvailability).to receive(:for_user).with(
        user, "claude", provider_account: pinned, now: anything
      ).and_return(state: "available")

      expect(call.provider_account).to eq(pinned)
    end

    it "preserves the single default-account compatibility path" do
      account = user.default_provider_account("claude")
      allow(App::ProviderAvailability).to receive(:for_user).with(
        user, "claude", now: anything
      ).and_return(state: "available")

      decision = call

      expect(decision.provider_account).to eq(account)
      expect(decision.candidate.account_id).to eq(account.public_id)
      expect(App::ProviderAvailability).not_to have_received(:for_user).with(
        user, "claude", provider_account: account, now: anything
      )
    end
  end
end

RSpec.describe ProviderRouting::AvailabilitySelector::Decision do
  def candidate(provider:)
    ProviderRouting::AvailabilitySelector.candidate(provider: provider)
  end

  def decision(availability:)
    described_class.new(
      candidate: candidate(provider: "codex"),
      original_candidate: candidate(provider: "claude"),
      reason: "provider_usage_exhausted",
      availability: availability,
      candidate_availability: nil,
      decided_at: Time.zone.parse("2026-01-01T00:00:00Z"),
      exhausted: false,
      routing_resolution: nil
    )
  end

  describe "#artifact" do
    it "surfaces the earliest reset_at from the real producer shape (string window keys, symbol reset_at key)" do
      availability = {
        state: "exhausted",
        usage: {
          windows: {
            "five_hour" => { reset_at: "2026-01-01T05:00:00Z" },
            "weekly" => { reset_at: "2026-01-05T00:00:00Z" }
          }
        }
      }

      artifact = decision(availability: availability).artifact

      expect(artifact.dig("unavailable", "reset_at")).to be_a(String).and eq("2026-01-01T05:00:00Z")
    end

    it "does not raise ArgumentError when reset_at values are a mix of Time objects and ISO8601 strings" do
      availability = {
        state: "exhausted",
        usage: {
          windows: {
            "five_hour" => { reset_at: Time.zone.parse("2026-01-01T05:00:00Z") },
            "weekly" => { reset_at: "2026-01-05T00:00:00Z" }
          }
        }
      }

      expect { decision(availability: availability).artifact }.not_to raise_error
      expect(decision(availability: availability).artifact.dig("unavailable", "reset_at")).to be_a(String).and eq("2026-01-01T05:00:00Z")
    end

    it "serializes reset_at as a plain ISO8601 string across a JSON round-trip, matching sibling timestamp fields" do
      availability = {
        state: "exhausted",
        usage: {
          windows: {
            "five_hour" => { reset_at: "2026-01-01T05:00:00Z" }
          }
        }
      }

      artifact = decision(availability: availability).artifact
      round_tripped = ActiveSupport::JSON.decode(ActiveSupport::JSON.encode(artifact))

      expect(round_tripped.dig("unavailable", "reset_at")).to eq("2026-01-01T05:00:00Z")
    end

    it "omits reset_at when no window carries one" do
      availability = { state: "exhausted", usage: {} }

      artifact = decision(availability: availability).artifact

      expect(artifact.dig("unavailable", "reset_at")).to be_nil
    end
  end
end
