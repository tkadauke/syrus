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
      allow(StepDispatcher).to receive(:work_gate_veto).with(workflow).and_return(veto)

      result = described_class.call(unit)

      expect(result).to be_blocked
      expect(result.reason).to eq("example_block")
      expect(result.details).to eq("repository_id" => repository.id)
    end

    it "falls back to the veto reason when the provider names no block reason" do
      bare = Syrus::Plugin::WorkPolicy::Veto.new(reason: "bare_veto", message: "Paused.")
      allow(StepDispatcher).to receive(:work_gate_veto).with(workflow).and_return(bare)

      expect(described_class.call(unit).reason).to eq("bare_veto")
    end

    it "passes when no work gate vetoes the workflow" do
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
      allow(ProviderAvailabilityPause).to receive(:call)

      expect(described_class.call(unit, step: collect)).to be_pass
      expect(ProviderAvailabilityPause).not_to have_received(:call)
    end

    it "still gates an agentic step, and a non-agentic step before the workflow starts" do
      decision = ProviderAvailabilityPause::Decision.new(
        pause: true, reason: "provider_usage_low", provider: "codex", threshold_percent: 10,
        remaining_percent: 7.0, retry_at: 1.day.from_now, availability: nil, failover: nil
      )
      allow(ProviderAvailabilityPause).to receive(:call).with(workflow: workflow).and_return(decision)
      collect = Step.create!(workflow: workflow, kind: "grader_collect", position: workflow.steps.maximum(:position) + 1)
      implement = Step.create!(workflow: workflow, kind: "implement", position: workflow.steps.maximum(:position) + 1)

      expect(described_class.call(unit, step: collect)).to be_blocked

      workflow.steps.order(:position).first.runs.create!(job: job, trigger_kind: "initial", state: "succeeded", finished_at: Time.current)
      expect(described_class.call(unit, step: implement)).to be_blocked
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
      allow(WorkflowAdmissionBudget).to receive(:call).with(workflow: workflow).and_return(decision)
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
      allow(WorkflowAdmissionBudget).to receive(:call).with(workflow: workflow).and_return(decision)
      allow(StepDispatcher).to receive(:hard_resource_pause?).with(decision).and_return(true)

      result = described_class.call(unit)

      expect(result).to be_blocked
      expect(result.reason).to eq("resource_safety")
    end
  end
end
