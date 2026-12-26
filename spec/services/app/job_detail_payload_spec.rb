require "rails_helper"
require "support/unlanding_feature"
require "tmpdir"
require "fileutils"

RSpec.describe App::JobDetailPayload do
  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user) }

  def payload_for(job)
    described_class.build(job: job, user: user)
  end

  def workflows_payload_for(job)
    described_class.workflows(job: job, user: user)
  end

  def provider_routing_payload_for(job)
    described_class.provider_routing(job: job, user: user)
  end

  def capture_sql
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      next if payload[:cached] || payload[:name] == "SCHEMA"

      queries << payload[:sql]
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  it "resolves configured agent providers once while building actions" do
    job = Factories.job_record(user: user, repository: repo, state: "queued")
    job.user = user
    allow(job.owner_user || user).to receive(:configured_agent_providers).once.and_return(%w[claude codex])

    actions = described_class.actions_payload(job: job, user: user).fetch(:actions)

    expect(actions[:feedback_agent_options]).to eq([ "codex" ])
    expect(actions[:rebase_agent_options]).to eq([ "codex" ])
  end

  it "separates execution management, review, claiming, and administration for a repository writer" do
    repo.update!(auto_merge_enabled: true)
    Factories.user(admin: true)
    writer = Factories.user
    RepositoryMembership.create!(repository: repo, user: writer, role: "write")
    job = Factories.job_record(user: user, repository: repo, state: "implemented")

    actions = described_class.actions_payload(job: job, user: writer).fetch(:actions)

    expect(actions).to include(
      can_manage_execution: false,
      can_review: true,
      can_claim: true,
      can_administer: false,
      can_approve: true,
      can_retry: false,
      can_manage_tags: false
    )
  end

  it "offers review without claiming or execution management to a read-tier final-say approver" do
    repo.update!(auto_merge_enabled: true)
    Factories.user(admin: true)
    reviewer = Factories.user
    RepositoryMembership.create!(repository: repo, user: reviewer, role: "read")
    RepositoryFinalApprover.create!(repository: repo, user: reviewer)
    repo.update!(review_policy: "final_say")
    job = Factories.job_record(user: user, repository: repo, state: "implemented")

    actions = described_class.actions_payload(job: job, user: reviewer).fetch(:actions)

    expect(actions).to include(
      can_manage_execution: false,
      can_review: true,
      can_claim: false,
      can_approve: true
    )
  end

  it "updates execution capabilities when effective ownership changes" do
    Factories.user(admin: true)
    new_owner = Factories.user
    RepositoryMembership.create!(repository: repo, user: new_owner, role: "read")
    job = Factories.job_record(user: user, repository: repo, state: "queued")

    expect(described_class.actions_payload(job: job, user: new_owner).dig(:actions, :can_manage_execution)).to be(false)

    job.update!(owner_user: new_owner)

    expect(described_class.actions_payload(job: job.reload, user: new_owner).dig(:actions, :can_manage_execution)).to be(true)
  end

  it "reports unlanding unavailable and omits the action path when the flag is off" do
    original = Factories.job_record(
      user: user, repository: repo, state: "closed", closure_reason: "pr_merged", landed_sha: "original"
    )

    payload = payload_for(original)

    expect(payload.dig(:job, :unland)).to include(available: false, state: nil)
    expect(payload.dig(:actions, :can_unland)).to be(false)
    expect(payload.dig(:paths, :app_unland_path)).to be_nil
  end

  it "offers the unland action and path when the flag is on" do
    enable_unlanding!
    original = Factories.job_record(
      user: user, repository: repo, state: "closed", closure_reason: "pr_merged", landed_sha: "original"
    )

    payload = payload_for(original)

    expect(payload.dig(:job, :unland)).to include(available: true, state: "landed")
    expect(payload.dig(:actions, :can_unland)).to be(true)
    expect(payload.dig(:paths, :app_unland_path)).to eq("/api/v1/app/jobs/#{original.id}/unland")
  end

  it "keeps in-flight and historical rollback presentation when the flag is off" do
    original = Factories.job_record(
      user: user, repository: repo, state: "closed", closure_reason: "pr_merged", landed_sha: "original"
    )
    rollback = Factories.job_record(user: user, repository: repo, rollback_of: original, state: "running")

    expect(payload_for(original).dig(:job, :unland)).to include(available: false, state: "in_progress")
    rollback.update!(state: "closed", closure_reason: "pr_merged", landed_sha: "rollback")
    payload = payload_for(original.reload)
    expect(payload.dig(:job, :unland)).to include(state: "reverted")
    expect(payload.dig(:job, :unlanded_by)).to include(id: rollback.id)
    expect(payload_for(rollback).dig(:job, :rollback_of)).to include(id: original.id)
  end

  it "exposes rollback provenance in both directions" do
    original = Factories.job_record(
      user: user, repository: repo, state: "closed", closure_reason: "pr_merged", landed_sha: "original"
    )
    rollback = Factories.job_record(
      user: user, repository: repo, rollback_of: original,
      state: "closed", closure_reason: "pr_merged", landed_sha: "rollback"
    )

    expect(payload_for(original).dig(:job, :unlanded_by)).to include(id: rollback.id, slug: rollback.slug)
    expect(payload_for(rollback).dig(:job, :rollback_of)).to include(id: original.id, slug: original.slug)
  end

  it "keeps the original closed while projecting active and failed rollback progress" do
    original = Factories.job_record(
      user: user, repository: repo, state: "closed", closure_reason: "pr_merged", landed_sha: "original"
    )
    rollback = Factories.job_record(user: user, repository: repo, rollback_of: original, state: "running")

    active = payload_for(original)
    expect(active.dig(:job, :unland)).to include(state: "in_progress", rollback_job: include(id: rollback.id, path: "/jobs/#{rollback.id}"))
    expect(original.reload).to be_closed

    rollback.update!(state: "failed")
    expect(payload_for(original).dig(:job, :unland)).to include(state: "failed")
  end

  it "projects a coordinated Epic rollback onto each child Job" do
    epic = Factories.epic(user: user, repository: repo, state: "in_progress")
    original = Factories.job_record(
      user: user, repository: repo, epic: epic,
      state: "closed", closure_reason: "pr_merged", landed_sha: "original"
    )
    epic.update_column(:state, "done")
    rollback = Factories.job_record(
      user: user, repository: repo, rollback_epic: epic,
      state: "closed", closure_reason: "pr_merged", landed_sha: "rollback"
    )

    payload = payload_for(original.reload)

    expect(payload.dig(:job, :unlanded_by)).to include(id: rollback.id, slug: rollback.slug)
    expect(payload.dig(:job, :unland)).to include(
      state: "reverted", rollback_job: include(id: rollback.id, path: "/jobs/#{rollback.id}")
    )
  end

  def attach_work_unit(workflow, member_jobs:, kind: workflow.trigger_kind, state: "running", blocked_reason: nil, blocked_details: nil)
    primary = member_jobs.first
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: primary.repository,
      scope_type: primary.epic_id.present? ? "epic" : "job",
      scope_id: primary.epic_id.presence || primary.id,
      actor: primary.user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: kind,
      state: state,
      repository: primary.repository,
      scope_type: intent.scope_type,
      scope_id: intent.scope_id,
      workflow: workflow,
      blocked_reason: blocked_reason,
      blocked_details: blocked_details || (blocked_reason ? { "source" => "spec" } : {})
    )
    member_jobs.each_with_index do |job, index|
      unit.work_unit_members.create!(job: job, role: index.zero? ? "primary" : "member")
    end
    unit
  end

  it "uses the same current blocker as the dashboard when main_broken is historical" do
    job = Factories.job_record(user: user, repository: repo, state: "queued")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "queued", artifacts: { "main_broken" => true })
    attach_work_unit(
      workflow,
      member_jobs: [ job ],
      state: "blocked",
      blocked_reason: "stack_dependencies_not_ready",
      blocked_details: { "start_blocked_reason" => "stack_dependencies_not_ready" }
    )

    expect(payload_for(job).dig(:job, :start_blocked_reason)).to eq("stack_dependencies_not_ready")
  end

  it "exposes active provider routing hold wake details" do
    job = Factories.job(user: user, repository: repo)
    workflow = job.workflows.first
    rule = ProviderRoutingRule.create!(
      scope_type: "job", scope_id: job.id, task_key: "initial", candidates: [],
      action: { type: "hold", reason: "Await approval", resumption: { mode: "until_time", at: 1.hour.from_now.iso8601 } }
    )
    wake_at = 1.hour.from_now.change(usec: 0)
    hold = ProviderRoutingHold.create!(
      workflow: workflow, provider_routing_rule: rule, resumption_mode: "until_time",
      next_reevaluation_at: wake_at, reason: "Await approval",
      condition_evidence: { "matched" => true },
      matched_scope: { "source_scope" => "job", "source_id" => job.id }
    )

    expect(provider_routing_payload_for(job).fetch(:active_provider_routing_holds)).to contain_exactly(
      include(id: hold.id, workflow_id: workflow.id, reason: "Await approval", resumption_mode: "until_time", next_reevaluation_at: wake_at.iso8601)
    )
  end
end
