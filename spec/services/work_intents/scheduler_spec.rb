require "rails_helper"

RSpec.describe WorkIntents::Scheduler do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository) }
  let(:intent) do
    WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: job.id,
      actor: user
    )
  end

  it "marks an intent waiting when a gate returns a typed wait result" do
    gate = Class.new do
      REASON = "policy_not_eligible"

      def self.call(_intent)
        WorkIntents::GateResult.wait(reason: REASON, retry_at: 1.minute.from_now, details: { "policy" => "closed" })
      end
    end

    result = described_class.evaluate!(intent, gates: [ gate ])

    expect(result).to be_waiting
    expect(intent.reload).to have_attributes(state: "waiting", wait_reason: "policy_not_eligible")
    expect(intent.wait_details).to include("policy" => "closed")
  end

  it "clears a managed wait reason when its gates pass" do
    intent.wait!(reason: "dependency", details: { "blocked_by_job_ids" => [ 99 ] })

    result = described_class.evaluate!(intent, gates: [ WorkIntents::Gates::Dependency ])

    expect(result).to be_pass
    expect(intent.reload).to have_attributes(state: "requested", wait_reason: nil)
  end

  it "does not clear a wait reason outside the evaluated gates" do
    intent.wait!(reason: "approval", details: { "reviewers" => [ "owner" ] })

    result = described_class.evaluate!(intent, gates: [ WorkIntents::Gates::Dependency ])

    expect(result).to be_pass
    expect(intent.reload).to have_attributes(state: "waiting", wait_reason: "approval")
  end

  it "uses dependency as a default definition gate" do
    blocker = Factories.job_record(user: user, repository: repository, state: "implemented", issue_number: 99)
    JobDependency.create!(job: job, depends_on_job: blocker, source: "manual")

    result = described_class.evaluate!(intent)

    expect(result).to be_waiting
    expect(intent.reload).to have_attributes(state: "waiting", wait_reason: "dependency")
    expect(intent.wait_details).to include("blocked_by_job_ids" => [ blocker.id ])
  end

  it "keeps a queued child eligible on its standalone parent's branch throughout approval and landing" do
    parent = Factories.job_record(repository:, issue_number: 99, state: "implemented", branch_name: "syrus/parent", pr_number: 99)
    parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider, head_sha: "a" * 40)
    JobDependency.create!(job:, depends_on_job: parent, source: "manual")

    %w[implemented approved landing].each do |state|
      parent.update_column(:state, state)
      expect(described_class.evaluate!(intent)).to be_pass
      expect(job.reload).to be_queued
      expect(job).not_to be_dependencies_satisfied
      resolution = JobStackResolver.new(job).resolve!(apply: false)
      expect(resolution).to be_ready
      expect(resolution.parent).to eq(parent)
      expect(resolution.artifacts).to include(RebaseTarget::BASE_BRANCH_ARTIFACT => parent.branch_name)
    end
  end

  it "marks landing intents waiting when approval was withdrawn before launch" do
    landing_intent = WorkIntent.create!(
      kind: "auto_merge",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: job.id,
      actor: user
    )

    result = described_class.evaluate!(landing_intent)

    expect(result).to be_waiting
    expect(landing_intent.reload).to have_attributes(state: "waiting", wait_reason: "approval")
    expect(landing_intent.wait_details).to include("waiting_job_ids" => [ job.id ])
  end

  it "allows landing intents for jobs already approved or landing" do
    job.update!(state: "approved")
    landing_intent = WorkIntent.create!(
      kind: "auto_merge",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: job.id,
      actor: user
    )

    expect(described_class.evaluate!(landing_intent)).to be_pass

    job.update!(state: "landing")
    landing_intent.wait!(reason: "approval", details: { "waiting_job_ids" => [ job.id ] })

    expect(described_class.evaluate!(landing_intent)).to be_pass
    expect(landing_intent.reload).to have_attributes(state: "requested", wait_reason: nil)
  end

  it "starts a requested intent through a WorkUnit workflow attempt" do
    result = described_class.start_ready!(intent)

    expect(result).to be_started
    expect(result.workflow).to be_present
    expect(result.work_unit).to have_attributes(work_intent_id: intent.id, state: "queued")
    expect(result.work_unit.workflow).to eq(result.workflow)
    expect(result.workflow.first_step.runs.last).to be_queued
  end

  it "reports not_started when the launcher creates no run" do
    job.update!(state: "backlog")

    result = described_class.start_ready!(intent)

    expect(result).to be_not_started
    expect(result).not_to be_started
    expect(result.launch_result).to be_not_started
    expect(result.reason).to eq(StepDispatcher::BACKLOG_BLOCK_REASON)
    expect(result.workflow.first_step.runs).to be_empty
    expect(result.work_unit.reload).to be_blocked
    expect(intent.reload).to have_attributes(state: "requested", wait_reason: nil)
  end

  it "does not generically launch landing intents that must use the landing dispatcher" do
    job.update!(state: "approved")
    landing_intent = WorkIntent.create!(
      kind: "auto_merge",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: job.id,
      actor: user
    )

    expect {
      result = described_class.start_ready!(landing_intent)
      expect(result).to be_waiting
      expect(result.reason).to eq("policy_not_eligible")
    }.not_to change { WorkUnit.count }

    expect(landing_intent.reload).to have_attributes(state: "waiting", wait_reason: "policy_not_eligible")
    expect(landing_intent.wait_details).to include(
      "policy" => "domain_dispatcher_required",
      "kind" => "auto_merge"
    )
  end

  it "keeps domain-dispatched intents behind their dispatcher after a terminal attempt snapshot" do
    job.update!(state: "approved")
    landing_intent = WorkIntent.create!(
      kind: "auto_merge",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: job.id,
      actor: user
    )
    prior = WorkUnits::Launcher.instantiate_intent!(landing_intent)
    prior.work_unit.mark_terminal!("failed")

    expect {
      result = described_class.start_ready!(landing_intent)
      expect(result).to be_waiting
      expect(result.reason).to eq("policy_not_eligible")
    }.not_to change { landing_intent.work_units.count }

    expect(landing_intent.reload).to have_attributes(state: "waiting", wait_reason: "policy_not_eligible")
  end

  it "does not start a requested intent while another active WorkUnit owns it" do
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job, idempotency_key: "spec-intent")
    active_intent = workflow.work_unit.work_intent

    expect {
      result = described_class.start_ready!(active_intent)
      expect(result).to be_already_active
    }.not_to change { active_intent.work_units.count }
  end

  it "satisfies a stale initial intent already fulfilled by a later retry" do
    job.update!(state: "implemented", pr_number: 12_345, branch_name: "syrus/simulated")
    stale_workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    stale_intent = stale_workflow.work_unit.work_intent
    stale_workflow.update_columns(state: "cancelled", finished_at: 2.hours.ago, created_at: 3.hours.ago)
    stale_workflow.work_unit.mark_terminal!("cancelled")
    stale_workflow.work_unit.update_columns(preemption_reason: "epic_wide_workflow_active", finished_at: 2.hours.ago, created_at: 3.hours.ago)

    retry_workflow = WorkUnits::Launcher.instantiate(kind: "retry", job: job)
    retry_workflow.update_columns(state: "succeeded", started_at: 1.hour.ago, finished_at: 30.minutes.ago, created_at: 1.hour.ago)
    retry_workflow.work_unit.mark_terminal!("succeeded")
    retry_workflow.work_unit.update_columns(started_at: 1.hour.ago, finished_at: 30.minutes.ago, created_at: 1.hour.ago)

    expect {
      result = described_class.start_ready!(stale_intent.reload)
      expect(result).to be_already_satisfied
      expect(result.reason).to eq("fulfilled_by_later_job_work")
    }.not_to change { stale_intent.work_units.count }

    expect(stale_intent.reload).to be_satisfied
  end

  # Regression: an orphaned initial intent requested while the job's first
  # implementation was still running was relaunched once that implementation
  # succeeded, because only workflows *created* after the request counted.
  it "satisfies an initial intent requested while the succeeding implementation was already in flight" do
    job.update!(state: "implemented", pr_number: 12_346, branch_name: "syrus/simulated-in-flight")
    first = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    first.update_columns(state: "succeeded", created_at: 3.hours.ago, started_at: 3.hours.ago, finished_at: 1.hour.ago)
    first.work_unit.mark_terminal!("succeeded")
    first.work_unit.update_columns(created_at: 3.hours.ago, finished_at: 1.hour.ago)
    orphan = WorkIntent.create!(
      kind: "initial", state: "requested", repository: repository, scope_type: "job", scope_id: job.id,
      actor: user, source_type: "workflow_launch"
    )
    orphan.update_columns(created_at: 2.hours.ago, requested_at: 2.hours.ago)

    expect {
      result = described_class.start_ready!(orphan.reload)
      expect(result).to be_already_satisfied
    }.not_to change { job.workflows.count }

    expect(orphan.reload).to be_satisfied
  end

  it "still launches an initial intent requested after the job's last implementation finished" do
    job.update!(state: "implemented", pr_number: 12_347, branch_name: "syrus/simulated-finished")
    first = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    first.update_columns(state: "succeeded", created_at: 3.hours.ago, started_at: 3.hours.ago, finished_at: 2.hours.ago)
    first.work_unit.mark_terminal!("succeeded")
    later = WorkIntent.create!(
      kind: "initial", state: "requested", repository: repository, scope_type: "job", scope_id: job.id,
      actor: user, source_type: "workflow_launch"
    )
    later.update_columns(created_at: 1.hour.ago, requested_at: 1.hour.ago)

    expect(WorkIntents::Fulfillment.already_fulfilled?(later.reload)).to be(false)
  end

  it "relaunches a provider-blocked active unit when the job now resolves to a different provider" do
    job.update!(agent_provider: "claude", job_provider_setting: "codex", state: "running")
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job, agent_provider: "claude", idempotency_key: "spec-provider-switch")
    workflow.start!
    workflow.first_step.update!(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    workflow.first_step.runs.update_all(
      state: "succeeded",
      agent_provider: workflow.agent_provider,
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago,
      updated_at: Time.current
    )
    workflow.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)
    intent = workflow.work_unit.work_intent

    expect {
      result = described_class.start_ready!(intent)
      expect(result).to be_started
      expect(result.workflow.agent_provider).to eq("codex")
    }.to change { intent.work_units.count }.by(1)

    expect(workflow.reload).to be_cancelled
    expect(workflow.artifact("provider_relaunch")).to include(
      "previous_provider" => "claude",
      "desired_provider" => "codex"
    )
    expect(workflow.work_unit.reload).to have_attributes(state: "cancelled", preemption_reason: WorkUnits::StaleProviderRelauncher::PREEMPTION_REASON)
  end

  # Regression: a routing rule moved a Job off its default provider, and that
  # provider's usage hold blocked the workflow. Compared with the raw default,
  # the workflow looked stale, so it was cancelled and relaunched -- routed
  # the same way -- once a minute, forever.
  it "leaves a provider-blocked unit alone when routing still sends the job to its provider" do
    job.update!(agent_provider: "codex", job_provider_setting: "codex", state: "running")
    routed = ProviderRouting::AvailabilitySelector::Decision.new(
      candidate: ProviderRouting::AvailabilitySelector.candidate(provider: "claude"),
      original_candidate: ProviderRouting::AvailabilitySelector.candidate(provider: "codex"),
      reason: "matched_rule", availability: nil, candidate_availability: nil,
      decided_at: Time.current, exhausted: false, routing_resolution: nil
    )
    allow(ProviderRouting::AvailabilitySelector).to receive(:call).and_return(routed)
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job, idempotency_key: "spec-provider-routed")
    expect(workflow.agent_provider).to eq("claude")
    workflow.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)

    expect(WorkUnits::StaleProviderRelauncher.stale?(workflow.work_unit.reload)).to be(false)
    expect { described_class.start_ready!(workflow.work_unit.work_intent) }
      .not_to change { job.workflows.count }
    expect(workflow.reload).not_to be_cancelled
  end

  it "does not replace provider-blocked work when the routing decision flaps during release" do
    job.update!(agent_provider: "codex", job_provider_setting: "codex", state: "running")
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job, agent_provider: "claude", idempotency_key: "flapping-provider")
    workflow.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)
    decisions = %w[codex claude].cycle
    allow(ProviderRouting::AvailabilitySelector).to receive(:call) do
      provider = decisions.next
      ProviderRouting::AvailabilitySelector::Decision.new(
        candidate: ProviderRouting::AvailabilitySelector.candidate(provider: provider),
        original_candidate: ProviderRouting::AvailabilitySelector.candidate(provider: "codex"),
        reason: "matched_rule", availability: nil, candidate_availability: nil,
        decided_at: Time.current, exhausted: false, routing_resolution: nil
      )
    end

    expect(WorkUnits::StaleProviderRelauncher.release!(workflow.work_unit.reload)).to be(false)
    expect(workflow.reload).not_to be_cancelled
  end

  it "does not replace the same logical work twice for an unchanged routed provider" do
    job.update!(agent_provider: "codex", job_provider_setting: "codex", state: "running")
    original = WorkUnits::Launcher.instantiate(kind: "initial", job: job, agent_provider: "claude", idempotency_key: "bounded-provider-relaunch")
    original.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)
    intent = original.work_unit.work_intent

    expect(WorkUnits::StaleProviderRelauncher.release!(original.work_unit.reload)).to be(true)
    replacement = WorkUnits::Launcher.instantiate_intent!(intent, agent_provider: "claude")
    replacement.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)

    expect(WorkUnits::StaleProviderRelauncher.release!(replacement.work_unit.reload)).to be(false)
    expect(replacement.reload).not_to be_cancelled
    expect(intent.reload.payload_artifact(WorkUnits::StaleProviderRelauncher::RELAUNCH_GUARD_ARTIFACT)).to include(
      "last_desired_provider" => "codex",
      "relaunch_count" => 1
    )
  end

  it "bounds provider relaunches when routing decisions keep changing" do
    job.update!(agent_provider: "codex", job_provider_setting: "codex", state: "running")
    decisions = %w[codex codex claude claude codex codex].each
    allow(ProviderRouting::AvailabilitySelector).to receive(:call) do
      provider = decisions.next
      ProviderRouting::AvailabilitySelector::Decision.new(
        candidate: ProviderRouting::AvailabilitySelector.candidate(provider: provider),
        original_candidate: ProviderRouting::AvailabilitySelector.candidate(provider: "codex"),
        reason: "matched_rule", availability: nil, candidate_availability: nil,
        decided_at: Time.current, exhausted: false, routing_resolution: nil
      )
    end
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job, agent_provider: "claude", idempotency_key: "capped-provider-relaunch")
    intent = workflow.work_unit.work_intent

    %w[codex claude].each do |replacement_provider|
      workflow.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)
      expect(WorkUnits::StaleProviderRelauncher.release!(workflow.work_unit.reload)).to be(true)
      workflow = WorkUnits::Launcher.instantiate_intent!(intent, agent_provider: replacement_provider)
    end
    workflow.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)

    expect(WorkUnits::StaleProviderRelauncher.release!(workflow.work_unit.reload)).to be(false)
    expect(workflow.reload).not_to be_cancelled
    expect(intent.reload.payload_artifact(WorkUnits::StaleProviderRelauncher::RELAUNCH_GUARD_ARTIFACT)).to include(
      "last_desired_provider" => "claude",
      "relaunch_count" => WorkUnits::StaleProviderRelauncher::MAX_RELAUNCHES_PER_INTENT
    )
  end

  it "returns waiting instead of launching when intent gates block" do
    blocker = Factories.job_record(user: user, repository: repository, state: "implemented", issue_number: 99)
    JobDependency.create!(job: job, depends_on_job: blocker, source: "manual")

    expect {
      result = described_class.start_ready!(intent)
      expect(result).to be_waiting
      expect(result.reason).to eq("dependency")
    }.not_to change { WorkUnit.count }

    expect(intent.reload).to have_attributes(state: "waiting", wait_reason: "dependency")
  end

  it "records runaway-protection waits from default intent gates" do
    job.update!(runaway_protection: "too_many_failed_workflows")

    expect {
      result = described_class.start_ready!(intent)
      expect(result).to be_waiting
      expect(result.reason).to eq("runaway_protection_active")
    }.not_to change { WorkUnit.count }

    expect(intent.reload).to have_attributes(state: "waiting", wait_reason: "runaway_protection_active")
    expect(intent.wait_details).to include("protected_job_ids" => [ job.id ])
  end

  it "marks merge-train intents waiting until every open epic child is approved or landing" do
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    Factories.job_record(user: user, repository: repository, epic: epic, state: "approved", issue_number: 201)
    waiting = Factories.job_record(user: user, repository: repository, epic: epic, state: "implemented", issue_number: 202)
    train_intent = WorkIntent.create!(
      kind: "merge_train",
      state: "requested",
      repository: repository,
      scope_type: "epic",
      scope_id: epic.id,
      actor: user
    )

    result = described_class.evaluate!(train_intent)

    expect(result).to be_waiting
    expect(train_intent.reload).to have_attributes(state: "waiting", wait_reason: "approval")
    expect(train_intent.wait_details).to include("waiting_job_ids" => [ waiting.id ])
  end
end
