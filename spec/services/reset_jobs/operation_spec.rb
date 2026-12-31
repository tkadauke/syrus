require "rails_helper"

RSpec.describe ResetJobs::Operation do
  let_it_be(:user) { Factories.user(admin: true, github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user:) }
  let(:action) { ChatPendingAction.new(id: 91) }
  let(:api) { "https://api.github.com/repos/#{repository.slug}" }

  before do
    allow(WorkflowWorkspace).to receive(:cleanup_for).and_return(true)
  end

  it "returns a failed Job to normal queued admission with a fresh initial Workflow" do
    job = Factories.job_record(user:, repository:, state: "failed")

    described_class.new(job:, user:, reason: "Start over", pending_action: action).call

    expect(job.reload).to be_queued
    expect(job.workflows.where(trigger_kind: "initial")).to exist
  end

  # Regression: a failed Job always has its failed Workflow. Reset left that
  # Workflow failed, so the fresh start found the Job already started and
  # created nothing; the Job sat queued until the reconciler put it back to
  # failed.
  it "starts a fresh initial Workflow for a failed Job whose last attempt failed" do
    job = Factories.job_with_run(user:, repository:, state: "failed",
      workflow_attrs: { state: "failed" }, step_attrs: { state: "failed" }, run_attrs: { state: "failed" })
    failed_workflow = job.workflows.sole

    described_class.new(job:, user:, reason: "Start over", pending_action: action).call

    expect(job.reload).to be_queued
    fresh = job.workflows.where.not(id: failed_workflow.id)
    expect(fresh.where(trigger_kind: "initial")).to exist
    expect(failed_workflow.reload).to be_failed
  end

  # Regression: the runs query used `job_id = ? OR step_id IN (subquery)`,
  # which MySQL cannot serve from an index; a production reset scanned the
  # whole runs table for minutes and the request timed out.
  it "selects the Job's runs without an OR over a step subquery" do
    job = Factories.job_with_run(user:, repository:, state: "failed",
      workflow_attrs: { state: "failed" }, step_attrs: { state: "failed" }, run_attrs: { state: "failed" })
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?(%("runs")) }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.new(job:, user:, reason: "Start over", pending_action: action).call
    end

    expect(queries.grep(/"runs"\."job_id" = .* OR .*"runs"\."step_id" IN \(SELECT/i)).to be_empty
  end

  it "cancels active runtime history, every active WorkUnit, and releases its locks" do
    job = Factories.job_with_run(user:, repository:, state: "running",
      workflow_attrs: { state: "running" }, step_attrs: { state: "running" }, run_attrs: { state: "running" })
    workflow = job.workflows.sole
    historical_run = job.runs.sole
    runtime_unit = attach_work_unit(workflow, state: "running")
    intent = WorkIntent.create!(kind: "manual", state: "requested", repository:, scope_type: "job",
      scope_id: job.id, actor: user, source_type: "spec")
    other_unit = WorkUnit.create!(work_intent: intent, kind: "manual", state: "running", repository:,
      scope_type: "job", scope_id: job.id)
    other_unit.work_unit_members.create!(job:, role: "primary")
    lock = other_unit.work_unit_locks.create!(lock_key: "reset-spec:#{job.id}")

    described_class.new(job:, user:, reason: "Discard stale work", pending_action: action).call

    expect([ runtime_unit.reload, other_unit.reload ]).to all(be_cancelled)
    expect(lock.reload).not_to be_active
    expect(workflow.reload).to be_cancelled
    expect(workflow.artifacts).to include("reset_reason" => "Discard stale work", "reset_actor_id" => user.id)
    expect(historical_run.reload.artifacts).to include("reset_reason" => "Discard stale work")
    expect(job.workflows.where(trigger_kind: "initial").count).to eq(2)
  end

  it "lists and cancels active compatibility Workflows and Runs without WorkUnit ownership" do
    job = Factories.job_with_run(user:, repository:, state: "running",
      workflow_attrs: { state: "running" }, step_attrs: { state: "running" }, run_attrs: { state: "running" })
    workflow = job.workflows.sole
    run = job.runs.sole

    expect(WorkUnits::Ownership.active_units_for_job(job)).to be_empty
    expect(described_class.destruction_summary(job)[:active_workflows]).to eq([ workflow.id ])

    described_class.new(job:, user:, reason: "Discard compatibility work", pending_action: action).call

    expect(workflow.reload).to be_cancelled
    expect(run.reload).to be_cancelled
    expect(workflow.artifacts).to include("reset_reason" => "Discard compatibility work")
    expect(run.artifacts).to include("reset_reason" => "Discard compatibility work")
  end

  it "lists and cancels an indirectly owned child Workflow" do
    epic = Factories.epic(user:, repository:)
    anchor = Factories.job_with_run(user:, repository:, epic:, state: "running", issue_number: 50,
      workflow_attrs: { state: "running", trigger_kind: "merge_train_validation" },
      step_attrs: { state: "running" }, run_attrs: { state: "running", trigger_kind: "merge_train_validation" })
    member = Factories.job_record(user:, repository:, epic:, state: "running", issue_number: 51)
    workflow = anchor.workflows.sole
    run = anchor.runs.sole
    unit = attach_work_unit(workflow, state: "running", kind: "merge_train_validation", member_jobs: [ anchor, member ])

    expect(workflow.job).to eq(anchor)
    expect(WorkDefinitions.for(unit.kind)).to be_child
    expect(described_class.destruction_summary(member)[:active_workflows]).to eq([ workflow.id ])

    described_class.new(job: member, user:, reason: "Reset member", pending_action: action).call

    expect(workflow.reload).to be_cancelled
    expect(unit.reload).to be_cancelled
    expect(run.reload).to be_cancelled
    expect(run.artifacts).to include("reset_reason" => "Reset member")
    expect(member.reload).to be_blocked_by_epic
  end

  it "removes an implemented Job's PR, branch, checkpoints, and workspace while retaining history" do
    job = Factories.job_with_run(user:, repository:, state: "implemented", branch_name: "syrus/old", pr_number: 12)
    workflow = job.workflows.sole
    run = job.runs.sole
    checkpoint = RunCheckpoint.create!(run:, workflow:, step: run.step, job:, repository:, user:,
      step_kind: run.step.kind, commit_sha: "a" * 40, remote_ref: RunCheckpoint.remote_ref_for(run), status: "published")

    close = stub_request(:patch, "#{api}/pulls/12").with(body: hash_including(state: "closed")).to_return_json(body: { state: "closed" })
    branch = stub_request(:delete, "#{api}/git/refs/heads/syrus/old").to_return(status: 204)
    ref = stub_request(:delete, "#{api}/git/#{checkpoint.remote_ref}").to_return(status: 204)
    described_class.new(job:, user:, reason: "Start clean", pending_action: action).call

    expect(close).to have_been_requested
    expect(branch).to have_been_requested
    expect(ref).to have_been_requested
    expect(WorkflowWorkspace).to have_received(:cleanup_for).with(workflow, force_local: true, actor: "reset_job", reason: "Start clean")
    expect(job.reload).to have_attributes(state: "queued", pr_number: nil, branch_name: nil)
    expect(job.workflows).to include(workflow)
    expect(RunCheckpoint.where(job:)).to be_empty
  end

  it "preserves the branch when closing the Job's pull request raises" do
    job = Factories.job_record(
      user:, repository:, state: "implemented", branch_name: "syrus/still-open", pr_number: 14
    )
    stub_request(:patch, "#{api}/pulls/14").to_return(status: 500)

    expect {
      described_class.new(job:, user:, reason: "Start clean", pending_action: action).call
    }.to raise_error(Octokit::ServerError)

    expect(a_request(:delete, %r{/git/refs/})).not_to have_been_made
    expect(job.reload).to have_attributes(
      state: "implemented", pr_number: 14, branch_name: "syrus/still-open"
    )
  end

  it "refuses a reset that becomes ineligible before destructive work begins" do
    job = Factories.job_with_run(user:, repository:, state: "implemented", branch_name: "syrus/landing", pr_number: 13,
      workflow_attrs: { state: "running", trigger_kind: "auto_merge" },
      step_attrs: { state: "running", kind: "auto_merge" },
      run_attrs: { state: "running", trigger_kind: "auto_merge" })
    workflow = job.workflows.sole
    run = job.runs.sole
    unit = attach_work_unit(workflow, state: "running", kind: "auto_merge")
    operation = described_class.new(job:, user:, reason: "Start clean", pending_action: action)

    expect(described_class.preflight(job)).to be_nil
    allow(Lineage).to receive(:lock_all!).and_wrap_original do |original, records|
      original.call(records)
      job.state = "landing"
      job.clear_changes_information
    end

    expect { operation.call }.to raise_error(ArgumentError)
    expect(a_request(:patch, "#{api}/pulls/13")).not_to have_been_made
    expect(a_request(:delete, %r{/git/refs/})).not_to have_been_made
    expect(WorkflowWorkspace).not_to have_received(:cleanup_for)
    expect(job.reload).to have_attributes(state: "implemented", pr_number: 13, branch_name: "syrus/landing")
    expect(workflow.reload).to be_running
    expect(run.reload).to be_running
    expect(unit.reload).to be_running
    expect(workflow.artifacts.to_h).not_to include("superseded_by_reset_at")
    expect(run.artifacts.to_h).not_to include("superseded_by_reset_at")
  end

  it "returns a Job with an unsatisfied dependency to blocked without starting work" do
    prerequisite = Factories.job_record(user:, repository:, state: "failed", issue_number: 42)
    job = Factories.job_record(user:, repository:, state: "failed", issue_number: 43)
    JobDependency.create!(job:, depends_on_job: prerequisite, source: "manual")

    described_class.new(job:, user:, reason: "Start over", pending_action: action).call

    expect(job.reload).to be_blocked_by_epic
    expect(job.workflows).to be_empty
  end

  it "refuses merged Jobs, live stacked parents, and active merge-train members" do
    merged = Factories.job_record(user:, repository:, state: "closed", closure_reason: "pr_merged")
    parent = Factories.job_record(user:, repository:, state: "failed", issue_number: 44)
    Factories.job_record(user:, repository:, state: "running", issue_number: 45,
      parent_job_id: parent.id, branch_name: "syrus/child")
    train_job = Factories.job_record(user:, repository:, state: "failed", issue_number: 46)
    train = MergeTrain.create!(repository:, base_branch: repository.default_branch, priority: "medium", state: "grading")
    MergeTrainMember.create!(merge_train: train, job: train_job, position: 0)

    expect(described_class.preflight(merged)).to include("create a new Job")
    expect(described_class.preflight(parent)).to include("Live stacked children", parent.stack_children.sole.slug)
    expect(described_class.preflight(train_job)).to include("cancel the merge train")
  end

  it "localizes refusal messages" do
    merged = Factories.job_record(user:, repository:, state: "closed", closure_reason: "pr_merged", issue_number: 60)

    %i[de la].each do |locale|
      I18n.with_locale(locale) do
        message = described_class.preflight(merged)
        expect(message).to include(merged.slug)
        expect(message).not_to eq(I18n.t("reset_jobs.refusals.merged", slug: merged.slug, locale: :en))
      end
    end
  end
end
