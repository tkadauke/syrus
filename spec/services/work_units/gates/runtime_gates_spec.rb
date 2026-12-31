require "rails_helper"

RSpec.describe "WorkUnit runtime gates" do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository) }
  let(:workflow) { WorkUnits::Launcher.instantiate(kind: "initial", job: job) }
  let(:unit) { workflow.work_unit }

  describe WorkUnits::Gates::WorkGateVeto do
    let(:veto) do
      Syrus::Plugin::WorkPolicy::Veto.new(
        reason: "example_veto",
        message: "Example plugin paused work.",
        details: { "repository_id" => repository.id, "block_reason" => "example_block" }
      )
    end

    it "blocks with the provider's block reason when a work gate vetoes the workflow" do
      allow(StepDispatcher).to receive(:work_gate_veto).and_call_original
      allow(StepDispatcher).to receive(:work_gate_veto).with(workflow).and_return(veto)

      result = described_class.call(unit)

      expect(result).to be_blocked
      expect(result.reason).to eq("example_block")
      expect(result.details).to eq("repository_id" => repository.id)
    end

    it "falls back to the veto reason when the provider names no block reason" do
      bare = Syrus::Plugin::WorkPolicy::Veto.new(reason: "bare_veto", message: "Paused.")
      allow(StepDispatcher).to receive(:work_gate_veto).and_call_original
      allow(StepDispatcher).to receive(:work_gate_veto).with(workflow).and_return(bare)

      expect(described_class.call(unit).reason).to eq("bare_veto")
    end

    it "passes when no work gate vetoes the workflow" do
      allow(StepDispatcher).to receive(:work_gate_veto).and_call_original
      allow(StepDispatcher).to receive(:work_gate_veto).with(workflow).and_return(nil)

      expect(described_class.call(unit)).to be_pass
    end
  end

  describe WorkUnits::Gates::ProviderAvailability do
    it "blocks with provider availability details when the provider pause service pauses" do
      retry_at = 15.minutes.from_now
      decision = ProviderAvailabilityPause::Decision.new(
        pause: true,
        reason: "provider_usage_low",
        provider: "codex",
        threshold_percent: 10,
        remaining_percent: 7.5,
        retry_at: retry_at,
        availability: { usage: { status: "warning" }, message: "Codex usage is low" },
        failover: nil
      )
      allow(ProviderAvailabilityPause).to receive(:call).and_call_original
      allow(ProviderAvailabilityPause).to receive(:call).with(workflow: workflow).and_return(decision)

      result = described_class.call(unit)

      expect(result).to be_blocked
      expect(result.reason).to eq("provider_availability")
      expect(result.retry_at).to eq(retry_at)
      expect(result.details).to include(
        "provider" => "codex",
        "threshold_percent" => 10,
        "remaining_percent" => 7.5,
        "usage_status" => "warning"
      )
    end

    # A provider pause protects the provider's usage. A started workflow's
    # non-agentic step spends none of it, and holding one stalled a merge
    # train's grade loop for a day.
    it "passes a started workflow's non-agentic step without consulting the provider pause" do
      first = workflow.steps.order(:position).first
      first.runs.create!(job: job, trigger_kind: "initial", state: "succeeded", finished_at: Time.current)
      collect = Step.create!(workflow: workflow, kind: "grader_collect", position: workflow.steps.maximum(:position) + 1)
      pause = ProviderAvailabilityPause::Decision.new(
        pause: true, reason: "provider_usage_low", provider: "codex", threshold_percent: 10,
        remaining_percent: 7.0, retry_at: 1.day.from_now, availability: nil, failover: nil
      )
      allow(ProviderAvailabilityPause).to receive(:for_step).and_return(pause)
      allow(ProviderAvailabilityPause).to receive(:call).and_return(pause)

      expect(described_class.call(unit, step: collect)).to be_pass
    end

    it "still gates an agentic step, and a non-agentic step before the workflow starts" do
      decision = ProviderAvailabilityPause::Decision.new(
        pause: true, reason: "provider_usage_low", provider: "codex", threshold_percent: 10,
        remaining_percent: 7.0, retry_at: 1.day.from_now, availability: nil, failover: nil
      )
      collect = Step.create!(workflow: workflow, kind: "grader_collect", position: workflow.steps.maximum(:position) + 1)
      implement = Step.create!(workflow: workflow, kind: "implement", position: workflow.steps.maximum(:position) + 1)
      allow(ProviderAvailabilityPause).to receive(:for_step).and_call_original
      allow(ProviderAvailabilityPause).to receive(:for_step).with(collect, hash_including(workflow:)).and_return(decision)
      allow(ProviderAvailabilityPause).to receive(:for_step).with(implement, hash_including(workflow:)).and_return(decision)

      expect(described_class.call(unit, step: collect)).to be_blocked

      workflow.steps.order(:position).first.runs.create!(job: job, trigger_kind: "initial", state: "succeeded", finished_at: Time.current)
      expect(described_class.call(unit, step: implement)).to be_blocked
    end

    # Regression: a started Codex merge train's landing fix sat behind a
    # Codex low-usage pause for a day although the owner's routing rules send
    # work to Claude while Codex is under 25%, and Claude was available. The
    # gate judged the workflow's provider, not the one routing picks for the
    # step, so it held work that would never spend Codex.
    context "when a started workflow's agentic step is routed away from the paused provider" do
      let(:user) { Factories.user(claude_oauth_token: "sk-ant-oat01-abc", codex_auth_mode: "api_key", codex_api_key: "sk-test") }
      let(:low_codex) do
        { provider: "codex", state: "available", usage: { remaining_percent: 7.0, observed_at: Time.current.iso8601 } }
      end

      before do
        user.update!(agent_provider: "codex", provider_availability_pause_thresholds: { "codex" => 10 })
        workflow.update!(agent_provider: "codex")
        workflow.steps.order(:position).first.runs.create!(job: job, trigger_kind: "initial", agent_provider: "codex", state: "succeeded", finished_at: Time.current)
        allow(AgentProviders::Codex).to receive(:refresh_stale_usage!)
        allow(AgentProviders::Claude).to receive(:refresh_stale_usage!)
        allow(App::ProviderAvailability).to receive(:for_user) do |_user, provider, **|
          provider == "codex" ? low_codex : { provider: provider, state: "available" }
        end
      end

      def route_rule!(position:, candidates:, conditions: {})
        ProviderRoutingRule.create!(
          scope_type: "user", scope_id: user.id, position: position,
          trigger: { type: "default" }, conditions: conditions,
          action: { type: "route", strategy: "fallback_order", candidates: candidates.map { |provider| { provider: provider } } }
        )
      end

      it "passes when routing fails the step over to an available provider" do
        route_rule!(position: 1, conditions: { usage: { provider: "codex", remaining_percent_less_than: 25 } }, candidates: %w[claude codex])
        route_rule!(position: 2, candidates: %w[codex claude])
        step = Step.create!(workflow: workflow, kind: "landing_fix", position: workflow.steps.maximum(:position) + 1)

        expect(described_class.call(unit, step: step)).to be_pass
        expect(workflow.reload.agent_provider).to eq("codex")
      end

      it "still blocks under single-provider routing" do
        route_rule!(position: 1, candidates: %w[codex])
        step = Step.create!(workflow: workflow, kind: "landing_fix", position: workflow.steps.maximum(:position) + 1)

        result = described_class.call(unit, step: step)

        expect(result).to be_blocked
        expect(result.details).to include("reason" => "provider_usage_low", "provider" => "codex")
      end

      it "still blocks when every routed candidate is unavailable" do
        route_rule!(position: 1, candidates: %w[claude codex])
        allow(App::ProviderAvailability).to receive(:for_user) do |_user, provider, **|
          provider == "codex" ? low_codex : { provider: provider, state: "rate_limited", open: true }
        end
        step = Step.create!(workflow: workflow, kind: "landing_fix", position: workflow.steps.maximum(:position) + 1)

        expect(described_class.call(unit, step: step)).to be_blocked
      end
    end

    it "passes when provider availability allows the workflow" do
      decision = ProviderAvailabilityPause::Decision.new(
        pause: false,
        reason: nil,
        provider: "codex",
        threshold_percent: 10,
        remaining_percent: nil,
        retry_at: nil,
        availability: nil,
        failover: nil
      )
      allow(ProviderAvailabilityPause).to receive(:call).and_call_original
      allow(ProviderAvailabilityPause).to receive(:call).with(workflow: workflow).and_return(decision)

      expect(described_class.call(unit)).to be_pass
    end

    it "repins an unstarted workflow when provider availability chooses failover" do
      failover = ProviderRouting::AvailabilitySelector::Decision.new(
        candidate: ProviderRouting::Resolver::Candidate.new(provider: "codex", model: nil, effort_level: nil),
        original_candidate: ProviderRouting::Resolver::Candidate.new(provider: "claude", model: nil, effort_level: nil),
        reason: "provider_unavailable",
        availability: { state: "open", evidence: { current: { observed_at: 1.minute.ago.iso8601 } } },
        candidate_availability: nil,
        decided_at: Time.current,
        exhausted: false,
        routing_resolution: nil,
        decision_mode: "availability_failover"
      )
      decision = ProviderAvailabilityPause::Decision.new(
        pause: false,
        reason: "provider_unavailable",
        provider: "claude",
        threshold_percent: 10,
        remaining_percent: nil,
        retry_at: nil,
        availability: { state: "open" },
        failover: failover
      )
      workflow.update!(agent_provider: "claude")
      allow(ProviderAvailabilityPause).to receive(:call).and_call_original
      allow(ProviderAvailabilityPause).to receive(:call).with(workflow: workflow).and_return(decision)

      result = described_class.call(unit)

      expect(result).to be_pass
      expect(workflow.reload.agent_provider).to eq("codex")
      expect(workflow.artifact("provider_failover_decision")).to include(
        "original_provider" => "claude",
        "selected_provider" => "codex",
        "automatic_failover" => true
      )
    end

    it "does not repin a workflow that already has a run" do
      failover = ProviderRouting::AvailabilitySelector::Decision.new(
        candidate: ProviderRouting::Resolver::Candidate.new(provider: "codex", model: nil, effort_level: nil),
        original_candidate: ProviderRouting::Resolver::Candidate.new(provider: "claude", model: nil, effort_level: nil),
        reason: "provider_unavailable",
        availability: { state: "open" },
        candidate_availability: nil,
        decided_at: Time.current,
        exhausted: false,
        routing_resolution: nil,
        decision_mode: "availability_failover"
      )
      decision = ProviderAvailabilityPause::Decision.new(
        pause: false,
        reason: "provider_unavailable",
        provider: "claude",
        threshold_percent: 10,
        remaining_percent: nil,
        retry_at: nil,
        availability: { state: "open" },
        failover: failover
      )
      workflow.update!(agent_provider: "claude")
      workflow.first_step.runs.create!(job: job, user: user, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
      allow(ProviderAvailabilityPause).to receive(:call).and_call_original
      allow(ProviderAvailabilityPause).to receive(:call).with(workflow: workflow).and_return(decision)

      expect(described_class.call(unit)).to be_pass
      expect(workflow.reload.agent_provider).to eq("claude")
    end
  end

  describe WorkUnits::Gates::AdmissionControl do
    it "blocks with admission-control details when workflow admission delays the workflow" do
      retry_at = 10.minutes.from_now
      decision = WorkflowAdmissionBudget::Decision.new(
        action: "delay_until",
        reason: "predicted_budget_pressure_high",
        pressure: { "cpu_pressure" => 120.0 },
        delay_until: retry_at,
        override: nil,
        details: { "decision_basis" => "prediction" }
      )
      allow(WorkflowAdmissionBudget).to receive(:call).and_call_original
      allow(WorkflowAdmissionBudget).to receive(:call).with(workflow: workflow).and_return(decision)
      allow(StepDispatcher).to receive(:hard_resource_pause?).and_call_original
      allow(StepDispatcher).to receive(:hard_resource_pause?).with(decision).and_return(false)

      result = described_class.call(unit)

      expect(result).to be_blocked
      expect(result.reason).to eq("admission_control")
      expect(result.retry_at).to eq(retry_at)
      expect(result.details).to include(
        "action" => "delay_until",
        "reason" => "predicted_budget_pressure_high"
      )
    end

    it "maps hard host pressure to resource_safety" do
      decision = WorkflowAdmissionBudget::Decision.new(
        action: "requires_override",
        reason: "worker_memory_exhausted",
        pressure: { "memory_used_percent" => 97.0 },
        delay_until: nil,
        override: nil,
        details: {}
      )
      allow(WorkflowAdmissionBudget).to receive(:call).and_call_original
      allow(WorkflowAdmissionBudget).to receive(:call).with(workflow: workflow).and_return(decision)
      allow(StepDispatcher).to receive(:hard_resource_pause?).and_call_original
      allow(StepDispatcher).to receive(:hard_resource_pause?).with(decision).and_return(true)

      result = described_class.call(unit)

      expect(result).to be_blocked
      expect(result.reason).to eq("resource_safety")
    end
  end
end
