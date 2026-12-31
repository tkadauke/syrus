require "rails_helper"

RSpec.describe WorkUnits::StartBlock do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository) }
  let(:workflow) { WorkUnits::Launcher.instantiate(kind: "initial", job: job) }

  def enable_main_health_blocking!
    repository.update!(
      risk_profile: "production",
      main_branch_health_enabled: true,
      main_branch_repair_blocks_work: true,
      landing_paused: true,
      ci_health: "broken"
    )
  end

  it "reports blocked_since from the block episode, not the last re-check" do
    enable_main_health_blocking!
    workflow.work_unit.block!(reason: "main_branch_health", blocked_until: 5.minutes.from_now)
    blocked_at = workflow.work_unit.reload.blocked_at

    # The re-check that used to reset the clock: same reason, fresh touch.
    travel_to(45.minutes.from_now) do
      workflow.work_unit.block!(reason: "main_branch_health", blocked_until: 5.minutes.from_now)

      explanation = described_class.explain(workflow.reload)

      expect(explanation[:blocked_since]).to be_within(1.second).of(blocked_at)
      expect(explanation[:blocked_since]).to be < 40.minutes.ago
    end
  end

  it "prefers WorkUnit blocked state over legacy workflow start-block artifacts" do
    artifact_next_check_at = 5.minutes.from_now
    work_unit_blocked_until = 20.minutes.from_now
    workflow.update!(
      artifacts: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "start_blocked_details" => { "reason" => "budget" },
        "start_blocked_next_check_at" => artifact_next_check_at.iso8601
      }
    )
    workflow.work_unit.block!(
      reason: "provider_availability",
      blocked_until: work_unit_blocked_until,
      details: { "provider" => "codex" }
    )

    block = described_class.for(workflow)

    expect(block.reason).to eq("provider_availability")
    expect(block.details).to eq("provider" => "codex")
    expect(block.next_check_at).to be_within(2.seconds).of(work_unit_blocked_until)
    expect(block.data).to include(
      reason: "provider_availability",
      next_check_at: work_unit_blocked_until.iso8601,
      details: { "provider" => "codex" }
    )
  end

  it "ignores legacy workflow start-block artifacts on WorkUnit-owned workflows" do
    next_check_at = 5.minutes.from_now
    workflow.update!(
      artifacts: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "start_blocked_details" => { "reason" => "budget" },
        "start_blocked_next_check_at" => next_check_at.iso8601
      }
    )

    block = described_class.for(workflow)

    expect(block.reason).to be_nil
    expect(block.details).to eq({})
    expect(block.next_check_at).to be_nil
    expect(block.blocked_for?(StepDispatcher::ADMISSION_BLOCK_REASON)).to be(false)
    expect(block.data).to eq({})
  end

  it "ignores start-block artifacts on legacy replay workflows" do
    replay = Workflow.create!(job: job, trigger_kind: "replay", state: "queued")
    replay.update!(
      artifacts: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "start_blocked_details" => { "reason" => "budget" },
        "start_blocked_next_check_at" => 5.minutes.from_now.iso8601
      }
    )

    block = described_class.for(replay)

    expect(block.reason).to be_nil
    expect(block.details).to eq({})
    expect(block.next_check_at).to be_nil
    expect(block.blocked_for?(StepDispatcher::ADMISSION_BLOCK_REASON)).to be(false)
    expect(block.data).to eq({})
  end

  it "ignores start-block artifacts on unowned non-replay workflows" do
    migrated = Workflow.create!(job: job, trigger_kind: "initial", state: "queued")
    migrated.update!(
      artifacts: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "start_blocked_details" => { "reason" => "budget" },
        "start_blocked_next_check_at" => 5.minutes.from_now.iso8601
      }
    )

    block = described_class.for(migrated)

    expect(block.reason).to be_nil
    expect(block.details).to eq({})
    expect(block.next_check_at).to be_nil
    expect(block.blocked_for?(StepDispatcher::ADMISSION_BLOCK_REASON)).to be(false)
    expect(block.data).to eq({})
  end

  it "falls back to WorkUnit blocked state when workflow artifacts are absent" do
    enable_main_health_blocking!
    blocked_until = 10.minutes.from_now
    workflow.work_unit.block!(
      reason: "main_branch_health",
      blocked_until: blocked_until,
      details: { "repository_id" => repository.id }
    )

    block = described_class.for(workflow)

    expect(block.reason).to eq("main_branch_health")
    expect(block.details).to include("repository_id" => repository.id)
    expect(block.next_check_at).to be_within(2.seconds).of(blocked_until)
    expect(block.data).to include(
      reason: "main_branch_health",
      next_check_at: blocked_until.iso8601,
      details: include("repository_id" => repository.id)
    )
    expect(block.blocked_for?(StepDispatcher::MAIN_HEALTH_BLOCK_REASON)).to be(true)
  end

  it "suppresses a stale WorkUnit main-health reason after recovery" do
    workflow.work_unit.block!(reason: "main_branch_health")

    expect(described_class.for(workflow).data).to eq({})
  end

  it "suppresses a stale WorkUnit main-health reason when policy does not block work" do
    repository.update!(
      risk_profile: "standard",
      main_branch_health_enabled: true,
      main_branch_repair_blocks_work: false,
      landing_paused: true,
      ci_health: "broken"
    )
    workflow.work_unit.block!(reason: "main_branch_health")

    expect(described_class.for(workflow).data).to eq({})
  end

  describe ".pause_reason?" do
    it "is true only for canonical WorkUnit::PAUSE_BLOCKED_REASONS values" do
      expect(described_class.pause_reason?("manual_pause")).to be(true)
      expect(described_class.pause_reason?("provider_availability")).to be(true)
      expect(described_class.pause_reason?("admission_control")).to be(false)
      expect(described_class.pause_reason?("resource_safety")).to be(false)
      expect(described_class.pause_reason?(nil)).to be(false)
      expect(described_class.pause_reason?("")).to be(false)
    end

    it "resolves raw legacy artifact reason strings to their canonical form before checking" do
      expect(described_class.pause_reason?("workflow_admission_budget")).to be(false)
      expect(described_class.pause_reason?("main_branch_broken")).to be(false)
      expect(described_class.pause_reason?("landing start blocked: workflow admission budget")).to be(false)
    end
  end

  describe ".explain" do
    it "reports a currently-blocked WorkUnit with the real reason" do
      blocked_until = 10.minutes.from_now
      workflow.work_unit.block!(
        reason: "provider_availability",
        blocked_until: blocked_until,
        details: { "provider" => "codex" }
      )

      explanation = described_class.explain(workflow)

      expect(explanation).to include(
        blocked_reason: "provider_availability",
        blocked_details: { "provider" => "codex" },
        available: true,
        historical: false
      )
      expect(explanation[:next_check_at]).to be_within(2.seconds).of(blocked_until)
      expect(explanation[:blocked_since]).to be_a(Time)
    end

    it "is honest that no historical blocked-reason record survives for an already-finished workflow" do
      workflow.work_unit.block!(reason: "provider_availability", blocked_until: 10.minutes.from_now, details: {})
      workflow.work_unit.unblock!
      workflow.update!(state: "succeeded", finished_at: 3.days.ago)

      explanation = described_class.explain(workflow)

      expect(explanation).to eq(
        blocked_reason: nil,
        blocked_since: nil,
        blocked_details: {},
        next_check_at: nil,
        available: false,
        historical: true
      )
    end
  end
end
