require "rails_helper"

RSpec.describe Epic, :ci_only do
  include ActiveJob::TestHelper

  before do
    clear_enqueued_jobs
  end

  describe "app events" do
    it "broadcasts a compact event when created" do
      repository = Factories.repository

      allow(AppUserChannel).to receive(:broadcast_to).and_call_original

      created = described_class.create!(user: repository.user, repository: repository, title: "Raise the forum")

      expect(AppUserChannel).to have_received(:broadcast_to).with(
        repository.user,
        hash_including(
          "v" => ApiVersion::CURRENT,
          "type" => "epic.updated",
          "resource" => "epic",
          "id" => created.id,
          "changed" => include("epic.created", "title", "repository_id")
        )
      )
    end

    it "broadcasts changed dashboard-relevant fields when updated" do
      epic = Factories.epic(title: "Raise the forum")

      allow(AppUserChannel).to receive(:broadcast_to).and_call_original

      epic.update!(state: "ready", title: "Raise the basilica")

      expect(AppUserChannel).to have_received(:broadcast_to).with(
        epic.user,
        hash_including(
          "v" => ApiVersion::CURRENT,
          "type" => "epic.updated",
          "resource" => "epic",
          "id" => epic.id,
          "changed" => include("epic.updated", "state", "title")
        )
      )
    end
  end

  it "defaults auto-approval to never and accepts grader-gated modes" do
    epic = Factories.epic
    expect(epic.auto_approve_mode).to eq("never")

    epic.update!(auto_approve_mode: "if_graders_pass")
    expect(epic.auto_approve_mode).to eq("if_graders_pass")
  end

  it "defaults dependency policy to linear" do
    repository = Factories.repository
    epic = Factories.epic(user: repository.user, repository: repository)

    expect(epic.epic_dependency_policy).to eq("linear")
    expect(epic.resolved_epic_dependency_policy).to eq("linear")
  end

  it "rejects unknown Epic dependency policy overrides" do
    epic = Factories.epic
    epic.epic_dependency_policy = "braided"

    expect(epic).not_to be_valid
    expect(epic.errors[:epic_dependency_policy]).to be_present
  end

  it "rejects the retired inherited Epic dependency policy" do
    epic = Factories.epic
    epic.epic_dependency_policy = "inherit"

    expect(epic).not_to be_valid
    expect(epic.errors[:epic_dependency_policy]).to be_present
  end

  it "keeps child Job epic titles in sync when renamed" do
    epic = Factories.epic(title: "Migration train")
    job = Factories.job_record(user: epic.user, repository: epic.repository, epic: epic)

    epic.update!(title: "Landing train")

    expect(job.reload.epic_title).to eq("Landing train")
  end

  it "rejects another user's pending child marker when the referenced Epic is created later" do
    marker_user = Factories.user
    marker_repository = Factories.repository(user: marker_user)
    epic_user = Factories.user
    epic_repository = Factories.repository(user: epic_user)
    epic_url = "https://github.com/acme/widgets/issues/77"
    job = Factories.job_record(
      user: marker_user,
      repository: marker_repository,
      state: "triaging",
      triaging_reason: "pending_epic_ref",
      pending_epic_reference: {
        "github_issue_url" => epic_url,
        "origin" => "github_issue"
      }
    )

    WorkflowActivity.synchronously do
      Factories.epic(
        user: epic_user,
        repository: epic_repository,
        github_issue_url: epic_url,
        origin: "github_issue"
      )
    end

    expect(job.reload).to have_attributes(
      epic_id: nil,
      triaging_reason: "classifier_pending",
      pending_epic_reference: {}
    )
    expect(WorkflowActivityEvent.where(job: job).sole.message).to include(
      "Epic marker ignored",
      "belongs to another user"
    )
  end

  it "records title and description versions with the current actor" do
    actor = Factories.user(email_address: "actor@example.com")
    epic = Factories.epic(title: "Migration train", description: "Old notes")

    Current.api_user = actor

    expect {
      epic.update!(title: "Landing train", description: "New notes")
    }.to change(EpicVersion, :count).by(1)

    version = epic.versions.last
    expect(version.user).to eq(actor)
    expect(version.title_before).to eq("Migration train")
    expect(version.title_after).to eq("Landing train")
    expect(version.description_before).to eq("Old notes")
    expect(version.description_after).to eq("New notes")
  ensure
    Current.reset
  end

  it "records system versions when no current actor is present" do
    epic = Factories.epic(title: "Migration train")

    expect {
      epic.update!(description: "System note")
    }.to change(EpicVersion, :count).by(1)

    version = epic.versions.last
    expect(version.user).to be_nil
    expect(version.title_before).to be_nil
    expect(version.title_after).to be_nil
    expect(version.description_before).to be_nil
    expect(version.description_after).to eq("System note")
  end

  it "does not record a version for unrelated updates" do
    epic = Factories.epic(title: "Migration train", state: "ready")

    expect {
      epic.update!(claimed_at: Time.current)
    }.not_to change(EpicVersion, :count)
  end

  it "rejects unknown auto-approval modes" do
    epic = Factories.epic
    epic.auto_approve_mode = "always"
    expect(epic).not_to be_valid
    expect(epic.errors[:auto_approve_mode]).to be_present
  end

  describe "#landing?" do
    it "is true while any child Job is landing, even though it is not a real Epic state" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      child_job(epic: epic, number: 10, closure_reason: "pr_merged")
      Factories.job_record(user: user, repository: repository, issue_number: 11, epic: epic, state: "landing")

      expect(epic.reload).to be_landing
    end

    it "is false when no child Job is landing" do
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      child_job(epic: epic, number: 10, closure_reason: "pr_merged")

      expect(epic.reload).not_to be_landing
    end
  end

  it "tracks claimed and unclaimed ownership state" do
    owner = Factories.user(email_address: "owner@example.com")
    unclaimed = Factories.epic(user: user, repository: repository, state: "ready")
    claimed = Factories.epic(user: user, repository: repository, state: "ready", owner: owner, claimed_at: 1.hour.ago)

    expect(described_class.unclaimed).to include(unclaimed)
    expect(described_class.claimed).to include(claimed)
    expect(described_class.owned_by(owner)).to include(claimed)
  end

  it "claims, unclaims, and prevents accidental takeover" do
    owner = Factories.user(email_address: "owner@example.com")
    other = Factories.user(email_address: "other@example.com")
    epic = Factories.epic(user: user, repository: repository, state: "ready")

    expect {
      epic.claim!(owner)
    }.to change { epic.reload.owner }.from(nil).to(owner)
      .and change { epic.claimed_at }.from(nil)

    expect {
      epic.claim!(other)
    }.to raise_error(ArgumentError)

    expect {
      epic.unclaim!(claimant: owner)
    }.to change { epic.reload.owner }.from(owner).to(nil)
      .and change { epic.claimed_at }.to(nil)
  end

  it "does not claim child Jobs to an owner who cannot execute the Epic repository" do
    owner = Factories.user(email_address: "owner@example.com")
    epic = Factories.epic(user: user, repository: repository, state: "ready")
    child = Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

    epic.claim!(owner)

    expect(child.reload.user).to eq(user)
  end

  it "scopes epics by nullable owner claims" do
    mine = Factories.user
    other = Factories.user
    mine_repo = Factories.repository(user: mine)
    other_repo = Factories.repository(user: other)

    claimed_by_mine = Factories.epic(user: mine, repository: mine_repo, owner_user: mine)
    claimed_by_other = Factories.epic(user: other, repository: other_repo, owner_user: other)
    unclaimed = Factories.epic(user: mine, repository: mine_repo, owner_user: nil)

    expect(described_class.claimed).to include(claimed_by_mine, claimed_by_other)
    expect(described_class.claimed).not_to include(unclaimed)
    expect(described_class.unclaimed).to include(unclaimed)
    expect(described_class.unclaimed).not_to include(claimed_by_mine)
    expect(described_class.owned_by(mine)).to contain_exactly(claimed_by_mine)
    expect(described_class.other_owned_by(mine)).to include(claimed_by_other)
    expect(described_class.other_owned_by(mine)).not_to include(claimed_by_mine, unclaimed)
  end

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  def child_job(epic:, number:, closure_reason: nil)
    job = Factories.job_record(user: user, repository: repository, issue_number: number, epic: epic)
    if closure_reason
      job.update!(closure_reason: closure_reason)
      job.close!
    end
    job
  end

  describe "#stuck?" do
    it "is true when in progress with all child Jobs closed but incomplete" do
      epic = described_class.create!(user: user, repository: repository, title: "Stalled train", state: "in_progress")
      child_job(epic: epic, number: 10, closure_reason: "cancelled")

      expect(epic.reload).to be_stuck
    end

    it "is false while open child Jobs remain" do
      epic = described_class.create!(user: user, repository: repository, title: "Active train", state: "in_progress")
      child_job(epic: epic, number: 10, closure_reason: "cancelled")
      child_job(epic: epic, number: 11)

      expect(epic.reload).not_to be_stuck
    end

    it "is false once the Epic is done" do
      epic = described_class.create!(user: user, repository: repository, title: "Completed train", state: "done")
      child_job(epic: epic, number: 10, closure_reason: "cancelled")

      expect(epic.reload).not_to be_stuck
    end

    it "is false for a historical jobless in-progress Epic (awaiting children, not stalled)" do
      epic = described_class.create!(user: user, repository: repository, title: "Fresh forum", state: "in_progress")

      expect(epic.reload).to be_in_progress
      expect(epic).not_to be_stuck
    end
  end

  describe "#all_jobs_closed?" do
    it "is true when every child Job is closed" do
      epic = described_class.create!(user: user, repository: repository, title: "Wrapped train", state: "in_progress")
      child_job(epic: epic, number: 10, closure_reason: "cancelled")
      child_job(epic: epic, number: 11, closure_reason: "pr_merged")

      expect(epic.reload).to be_all_jobs_closed
    end

    it "is false with no child Jobs or an open child Job" do
      empty = described_class.create!(user: user, repository: repository, title: "Empty train", state: "in_progress")
      active = described_class.create!(user: user, repository: repository, title: "Active train", state: "in_progress")
      child_job(epic: active, number: 10, closure_reason: "cancelled")
      child_job(epic: active, number: 11)

      expect(empty.reload).not_to be_all_jobs_closed
      expect(active.reload).not_to be_all_jobs_closed
    end
  end

  it "assigns an immutable display number separate from the editable title" do
    epic = described_class.create!(user: user, repository: repository, title: "First pass")

    expect(epic.number).to be_present
    expect(epic.slug).to eq("EPIC-#{epic.number}")

    expect {
      epic.update!(title: "Revised display name")
    }.not_to change(epic, :number)
  end

  it "auto-promotes backlog to ready when dependencies are done and child jobs are confirmed" do
    epic = described_class.create!(user: user, repository: repository, title: "Dependent")

    expect {
      child_job(epic: epic, number: 10)
    }.to change { epic.reload.state }.from("backlog").to("ready")
  end

  it "does not allow empty backlog Epics to move to ready" do
    epic = described_class.create!(user: user, repository: repository, title: "Dependent")

    expect(epic.reload).to be_backlog
    expect(epic.may_auto_ready?).to be false
  end

  it "does not release child Jobs for execution while an upstream Job dependency is unsatisfied" do
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 8, state: "queued")
    epic = described_class.create!(user: user, repository: repository, title: "Dependent", state: "in_progress")
    EpicDependency.create!(epic: epic, depends_on_job: prerequisite)

    expect(epic.reload).not_to be_releases_jobs_for_execution

    prerequisite.update!(closure_reason: "pr_merged")
    prerequisite.close!

    expect(epic.reload).to be_releases_jobs_for_execution
  end

  it "names an unfinished Epic once when historical explicit and derived rows overlap" do
    upstream = described_class.create!(user: user, repository: repository, title: "Deliver marble")
    epic = described_class.create!(user: user, repository: repository, title: "Build forum", state: "in_progress")
    now = Time.current
    EpicDependency.insert_all!([
      { epic_id: epic.id, depends_on_epic_id: upstream.id, derived: false, created_at: now, updated_at: now },
      { epic_id: epic.id, depends_on_epic_id: upstream.id, derived: true, created_at: now, updated_at: now }
    ])

    expect(epic.unfinished_dependency_names).to eq([ "Deliver marble" ])
  end

  describe "#all_jobs_approved?" do
    it "is true when every non-closed child Job is approved" do
      epic = described_class.create!(user: user, repository: repository, title: "Landing train")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 1, state: "approved")
      Factories.job_record(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 2,
        state: "closed",
        closure_reason: "pr_merged"
      )

      expect(epic.all_jobs_approved?).to be true
    end

    it "is false while any non-closed child Job is not approved" do
      epic = described_class.create!(user: user, repository: repository, title: "Landing train")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 1, state: "approved")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 2, state: "implemented")

      expect(epic.all_jobs_approved?).to be false
    end
  end

  describe "#fully_approved?" do
    it "is true when all work jobs are approved" do
      epic = described_class.create!(user: user, repository: repository, title: "Approvals pending")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 1, state: "approved")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 2, state: "approved")

      expect(epic.fully_approved?).to be true
    end

    it "is true when work jobs are a mix of approved, landing, and closed" do
      epic = described_class.create!(user: user, repository: repository, title: "Mixed approved states")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 1, state: "approved")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 2, state: "landing")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 3, state: "closed", closure_reason: "pr_merged")

      expect(epic.fully_approved?).to be true
    end

    it "is false when any work job is still pre-approval" do
      epic = described_class.create!(user: user, repository: repository, title: "Not fully approved")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 1, state: "approved")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 2, state: "implemented")

      expect(epic.fully_approved?).to be false
    end

    it "is false when there are no work jobs" do
      epic = described_class.create!(user: user, repository: repository, title: "Empty")

      expect(epic.fully_approved?).to be false
    end
  end

  describe "#fully_materialized_for_stack_rebase?" do
    it "is true when every open child has an implemented PR branch" do
      epic = described_class.create!(user: user, repository: repository, title: "Stack ready")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 1, state: "implemented", branch_name: "syrus/one", pr_number: 1)
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 2, state: "approved", branch_name: "syrus/two", pr_number: 2)
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 3, state: "closed", closure_reason: "pr_merged")

      expect(epic.fully_materialized_for_stack_rebase?).to be true
    end

    it "is false while a child has not produced a PR branch yet" do
      epic = described_class.create!(user: user, repository: repository, title: "Stack incomplete")
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 1, state: "implemented", branch_name: "syrus/one", pr_number: 1)
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 2, state: "running")

      expect(epic.fully_materialized_for_stack_rebase?).to be false
    end

    it "is false when there are no work jobs" do
      epic = described_class.create!(user: user, repository: repository, title: "Empty")

      expect(epic.fully_materialized_for_stack_rebase?).to be false
    end
  end

  it "does not auto-promote to ready while an Epic dependency is unfinished" do
    prerequisite = described_class.create!(user: user, repository: repository, title: "Prerequisite")
    epic = described_class.create!(user: user, repository: repository, title: "Dependent")
    EpicDependency.create!(epic: epic, depends_on_epic: prerequisite, derived: false)

    expect(epic.reload).to be_backlog
    expect(epic.may_auto_ready?).to be false
  end

  it "auto-promotes backlog dependents when their Epic dependency becomes done" do
    prerequisite = described_class.create!(user: user, repository: repository, title: "Prerequisite")
    epic = described_class.create!(user: user, repository: repository, title: "Dependent")
    EpicDependency.create!(epic: epic, depends_on_epic: prerequisite, derived: false)
    child_job(epic: epic, number: 10)

    expect(epic.reload).to be_backlog

    expect {
      prerequisite.override_state!("done")
    }.to change { epic.reload.state }.from("backlog").to("ready")
  end

  it "releases blocked child Jobs for in-progress dependents when their Epic dependency becomes done" do
    prerequisite = described_class.create!(user: user, repository: repository, title: "Prerequisite")
    epic = described_class.create!(user: user, repository: repository, title: "Dependent", state: "in_progress")
    EpicDependency.create!(epic: epic, depends_on_epic: prerequisite, derived: false)
    job = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      kind: "direct",
      issue_number: nil,
      issue_title: "Downstream work",
      issue_body: "Do the downstream work",
      state: "blocked_by_epic"
    )

    expect(job.workflows).to be_empty
    expect(epic.reload).not_to be_releases_jobs_for_execution

    expect {
      prerequisite.override_state!("done")
    }.to change { job.reload.state }.from("blocked_by_epic").to("queued")
      .and change { job.workflows.count }.by(1)
      .and change { job.runs.count }.by(1)

    expect(epic.reload).to be_in_progress
    expect(job.workflows.first.trigger_kind).to eq("initial")
  end

  # A Job can also depend on an Epic directly (JobDependency#depends_on_epic)
  # without being one of its children, and that dependency is satisfied once
  # the Epic is done. Nothing used to tell those Jobs when it happened: the
  # Epic's state-change hook propagates to dependent *Epics* only, and the
  # JobDependency row itself does not change, so its recheck-on-save hook never
  # fired either. The Job stayed queued after its upstream Epic landed.
  it "wakes a Job that depends on it directly once it is done" do
    upstream = described_class.create!(user: user, repository: repository, title: "Upstream")
    dependent = Factories.job_record(user: user, repository: repository, issue_number: 43, state: "queued")
    dependent.dependencies.create!(depends_on_epic: upstream, source: "manual")
    unrelated = Factories.job_record(user: user, repository: repository, issue_number: 44, state: "queued")

    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: dependent)
    other = WorkUnits::Launcher.instantiate(kind: "initial", job: unrelated)

    expect { upstream.override_state!("done") }.to change { workflow.first_step.runs.count }.from(0).to(1)
    expect(other.first_step.runs).to be_empty
  end

  it "does not wake a dependent Job while it is still unfinished" do
    upstream = described_class.create!(user: user, repository: repository, title: "Upstream")
    dependent = Factories.job_record(user: user, repository: repository, issue_number: 43, state: "queued")
    dependent.dependencies.create!(depends_on_epic: upstream, source: "manual")

    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: dependent)

    upstream.override_state!("in_progress")

    expect(workflow.first_step.runs).to be_empty
  end

  it "does not release blocked child Jobs when the dependency Epic is merely fully approved but not yet merged" do
    prerequisite = described_class.create!(user: user, repository: repository, title: "Upstream", state: "in_progress")
    epic = described_class.create!(user: user, repository: repository, title: "Downstream", state: "in_progress")
    EpicDependency.create!(epic: epic, depends_on_epic: prerequisite, derived: false)
    upstream_job = Factories.job_record(
      user: user, repository: repository, epic: prerequisite, issue_number: 1, state: "implemented"
    )
    downstream_job = Factories.job_record(
      user: user, repository: repository, epic: epic, kind: "direct",
      issue_number: nil, issue_title: "Downstream work", issue_body: "Do it",
      state: "blocked_by_epic"
    )

    expect(downstream_job.workflows).to be_empty
    expect(epic.reload).not_to be_releases_jobs_for_execution

    upstream_job.approve!(via: "operator")
    upstream_job.save!

    expect(downstream_job.reload).to be_blocked_by_epic
    expect(downstream_job.workflows).to be_empty
    expect(prerequisite.reload).to be_in_progress
    expect(epic.reload).to be_in_progress
  end

  describe "early dependency execution" do
    def materialized_job(epic:, number:, branch:, state: "implemented")
      job = Factories.job_record(
        user: user, repository: epic.repository, epic: epic, issue_number: number,
        state: state, branch_name: branch, pr_number: number
      )
      job.runs.create!(trigger_kind: "initial", agent_provider: job.agent_provider, head_sha: number.to_s * 40)
      job
    end

    before do
      allow(Feature).to receive(:early_epic_dependency_execution_enabled?).and_return(true)
    end

    it "preserves strict behavior when the feature is disabled" do
      allow(Feature).to receive(:early_epic_dependency_execution_enabled?).and_return(false)
      upstream = described_class.create!(user: user, repository: repository, title: "Upstream", state: "in_progress")
      materialized_job(epic: upstream, number: 11, branch: "syrus/upstream")
      downstream = described_class.create!(user: user, repository: repository, title: "Downstream", state: "in_progress")
      root = Factories.job_record(user: user, repository: repository, epic: downstream, issue_number: 12, state: "blocked_by_epic")
      EpicDependency.create!(epic: downstream, depends_on_epic: upstream, derived: false)

      expect(downstream.reload).not_to be_execution_dependencies_ready
      expect(downstream.landing_dependencies_satisfied?).to be(false)
      expect(root.reload.parent_job).to be_nil
    end

    it "anchors the downstream root to the unique upstream tail without satisfying landing" do
      upstream = described_class.create!(user: user, repository: repository, title: "Upstream", state: "in_progress")
      first = materialized_job(epic: upstream, number: 21, branch: "syrus/first")
      tail = materialized_job(epic: upstream, number: 22, branch: "syrus/tail")
      JobDependency.create!(job: tail, depends_on_job: first, source: "manual")
      downstream = described_class.create!(user: user, repository: repository, title: "Downstream", state: "in_progress")
      root = Factories.job_record(user: user, repository: repository, epic: downstream, issue_number: 23, state: "blocked_by_epic")
      EpicDependency.create!(epic: downstream, depends_on_epic: upstream, derived: false)

      expect(downstream.reload).to be_execution_dependencies_ready
      expect(downstream.landing_dependencies_satisfied?).to be(false)
      expect(root.reload.parent_job).to eq(tail)
      expect(root.dependencies.find_by(depends_on_job: tail)).to be_present

      %w[implemented approved landing].each do |state|
        tail.update_column(:state, state)
        expect(root.reload).to be_dependencies_satisfied_for_execution
        expect(root).not_to be_dependencies_satisfied

        result = JobStackResolver.new(root).resolve!(apply: false)
        expect(result).to be_ready
        expect(result.artifacts).to include(
          RebaseTarget::BASE_BRANCH_ARTIFACT => "syrus/tail",
          "stack_parent_job_id" => tail.id,
          "stack_parent_head_sha" => tail.head_sha
        )
      end
    end

    it "reports the remaining child confirmation blocker once dependencies are execution-ready" do
      upstream = described_class.create!(user: user, repository: repository, title: "Upstream", state: "in_progress")
      materialized_job(epic: upstream, number: 27, branch: "syrus/upstream")
      downstream = described_class.create!(user: user, repository: repository, title: "Downstream")
      Factories.job_record(
        user: user, repository: repository, epic: downstream, issue_number: 28,
        state: "triaging"
      )
      EpicDependency.create!(epic: downstream, depends_on_epic: upstream, derived: false)

      expect(downstream.reload).to be_execution_dependencies_ready
      expect {
        downstream.start_implementing!(actor: user)
      }.to raise_error(Epic::NotStartable, I18n.t!("api.epics.start_children_unconfirmed"))
    end

    it "releases a blocked downstream root when the upstream tail becomes implemented" do
      upstream = described_class.create!(user: user, repository: repository, title: "Upstream", state: "in_progress")
      tail = Factories.job_record(
        user: user, repository: repository, epic: upstream, issue_number: 24,
        state: "running", branch_name: "syrus/upstream-tail", pr_number: 24
      )
      tail.runs.create!(trigger_kind: "initial", agent_provider: tail.agent_provider, head_sha: "b" * 40)
      downstream = described_class.create!(user: user, repository: repository, title: "Downstream", state: "in_progress")
      root = Factories.job_record(
        user: user, repository: repository, epic: downstream, kind: "direct",
        issue_number: nil, issue_title: "Downstream work", issue_body: "Do it",
        state: "blocked_by_epic"
      )
      EpicDependency.create!(epic: downstream, depends_on_epic: upstream, derived: false)

      expect {
        tail.update!(state: "implemented")
      }.to change { root.reload.state }.from("blocked_by_epic").to("queued")
        .and change { root.workflows.count }.by(1)

      expect(root.reload.parent_job).to eq(tail)
      expect(downstream.reload).not_to be_landing_dependencies_satisfied
    end

    it "allows downstream approval while the upstream Epic is incomplete" do
      upstream = described_class.create!(user: user, repository: repository, title: "Upstream", state: "in_progress")
      materialized_job(epic: upstream, number: 25, branch: "syrus/upstream")
      downstream = described_class.create!(user: user, repository: repository, title: "Downstream", state: "in_progress")
      child = materialized_job(epic: downstream, number: 26, branch: "syrus/downstream")
      EpicDependency.create!(epic: downstream, depends_on_epic: upstream, derived: false)

      expect(downstream.reload).to be_execution_dependencies_ready
      expect(child.reload.may_approve?).to be(true)
      expect(child.can_add_job_approval?(user)).to be(true)
      expect { JobApproval.create!(job: child, user: user) }
        .to change { child.job_approvals.count }.by(1)
      expect { child.approve!(via: "operator") }
        .to change { child.reload.state }.from("implemented").to("approved")
    end

    it "forms one continuous stack across three dependent Epics" do
      epic_a = described_class.create!(user: user, repository: repository, title: "A", state: "in_progress")
      job_a = materialized_job(epic: epic_a, number: 31, branch: "syrus/a")
      epic_b = described_class.create!(user: user, repository: repository, title: "B", state: "in_progress")
      job_b = materialized_job(epic: epic_b, number: 32, branch: "syrus/b")
      EpicDependency.create!(epic: epic_b, depends_on_epic: epic_a, derived: false)
      epic_c = described_class.create!(user: user, repository: repository, title: "C", state: "in_progress")
      job_c = Factories.job_record(user: user, repository: repository, epic: epic_c, issue_number: 33, state: "blocked_by_epic")
      EpicDependency.create!(epic: epic_c, depends_on_epic: epic_b, derived: false)

      expect(epic_b.reload).to be_execution_dependencies_ready
      expect(epic_c.reload).to be_execution_dependencies_ready
      expect(job_b.reload.parent_job).to eq(job_a)
      expect(job_c.reload.parent_job).to eq(job_b)
      expect(epic_b.landing_dependencies_satisfied?).to be(false)
      expect(epic_c.landing_dependencies_satisfied?).to be(false)
    end

    it "blocks missing head identity, cross-repository dependencies, and nonlinear topology" do
      upstream = described_class.create!(user: user, repository: repository, title: "Incomplete", state: "in_progress")
      Factories.job_record(user: user, repository: repository, epic: upstream, issue_number: 41, state: "implemented", branch_name: nil, pr_number: 41)
      downstream = described_class.create!(user: user, repository: repository, title: "Downstream", state: "in_progress")
      Factories.job_record(user: user, repository: repository, epic: downstream, issue_number: 42, state: "blocked_by_epic")
      EpicDependency.create!(epic: downstream, depends_on_epic: upstream, derived: false)
      expect(downstream.reload).not_to be_execution_dependencies_ready

      other_repository = Factories.repository(user: user, owner: "other", name: "repo")
      cross_upstream = described_class.create!(user: user, repository: other_repository, title: "Cross", state: "in_progress")
      materialized_job(epic: cross_upstream, number: 43, branch: "syrus/cross")
      cross_downstream = described_class.create!(user: user, repository: repository, title: "Local", state: "in_progress")
      Factories.job_record(user: user, repository: repository, epic: cross_downstream, issue_number: 44, state: "blocked_by_epic")
      EpicDependency.create!(epic: cross_downstream, depends_on_epic: cross_upstream, derived: false)
      expect(cross_downstream.reload).not_to be_execution_dependencies_ready

      nonlinear = described_class.create!(user: user, repository: repository, title: "Legacy graph", state: "in_progress")
      materialized_job(epic: nonlinear, number: 45, branch: "syrus/one")
      materialized_job(epic: nonlinear, number: 46, branch: "syrus/two")
      blocked = described_class.create!(user: user, repository: repository, title: "Blocked", state: "in_progress")
      Factories.job_record(user: user, repository: repository, epic: blocked, issue_number: 47, state: "blocked_by_epic")
      EpicDependency.create!(epic: blocked, depends_on_epic: nonlinear, derived: false)
      expect(blocked.reload).not_to be_execution_dependencies_ready
    end

    it "does not release from failed or cancelled upstream work" do
      %w[failed cancelled].each_with_index do |closure_reason, index|
        upstream = described_class.create!(user: user, repository: repository, title: "Upstream #{closure_reason}", state: "in_progress")
        materialized_job(epic: upstream, number: 50 + index, branch: "syrus/#{closure_reason}").update!(
          state: "closed", closure_reason: closure_reason
        )
        downstream = described_class.create!(user: user, repository: repository, title: "Downstream #{closure_reason}", state: "in_progress")
        Factories.job_record(user: user, repository: repository, epic: downstream, issue_number: 60 + index, state: "blocked_by_epic")
        EpicDependency.create!(epic: downstream, depends_on_epic: upstream, derived: false)

        expect(downstream.reload).not_to be_execution_dependencies_ready
        expect(downstream).not_to be_landing_dependencies_satisfied
      end
    end
  end

  it "releases blocked child Jobs once the dependency Epic actually completes (all jobs merged)" do
    prerequisite = described_class.create!(user: user, repository: repository, title: "Upstream", state: "in_progress")
    epic = described_class.create!(user: user, repository: repository, title: "Downstream", state: "in_progress")
    EpicDependency.create!(epic: epic, depends_on_epic: prerequisite, derived: false)
    upstream_job = Factories.job_record(
      user: user, repository: repository, epic: prerequisite, issue_number: 1, state: "approved"
    )
    downstream_job = Factories.job_record(
      user: user, repository: repository, epic: epic, kind: "direct",
      issue_number: nil, issue_title: "Downstream work", issue_body: "Do it",
      state: "blocked_by_epic"
    )

    expect(downstream_job.workflows).to be_empty

    expect {
      upstream_job.update!(closure_reason: "pr_merged")
      upstream_job.close!
    }.to change { downstream_job.reload.state }.from("blocked_by_epic").to("queued")
      .and change { downstream_job.workflows.count }.by(1)

    expect(prerequisite.reload).to be_done
    expect(epic.reload).to be_in_progress
  end

  it "releases blocked child Jobs when an in-progress Epic's Job dependency completes" do
    prerequisite = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 41,
      state: "approved"
    )
    epic = described_class.create!(user: user, repository: repository, title: "Dependent", state: "in_progress")
    EpicDependency.create!(epic: epic, depends_on_job: prerequisite, derived: false)
    job = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      kind: "direct",
      issue_number: nil,
      issue_title: "Downstream work",
      issue_body: "Do the downstream work",
      state: "blocked_by_epic"
    )

    expect(job.workflows).to be_empty
    expect(epic.reload).not_to be_releases_jobs_for_execution

    expect {
      prerequisite.update!(closure_reason: "pr_merged")
      prerequisite.close!
    }.to change { job.reload.state }.from("blocked_by_epic").to("queued")
      .and change { job.workflows.count }.by(1)
      .and change { job.runs.count }.by(1)

    expect(epic.reload).to be_in_progress
    expect(job.workflows.first.trigger_kind).to eq("initial")
  end

  it "treats an already-started child initial WorkUnit as benign when a Job dependency release races" do
    prerequisite = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 42,
      state: "approved"
    )
    epic = described_class.create!(user: user, repository: repository, title: "Dependent", state: "in_progress")
    EpicDependency.create!(epic: epic, depends_on_job: prerequisite, derived: false)
    job = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      kind: "direct",
      issue_number: nil,
      issue_title: "Downstream work",
      issue_body: "Do the downstream work",
      state: "blocked_by_epic"
    )
    intent = WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: job.id,
      priority: job.priority,
      actor: user,
      source_type: "workflow_launch"
    )
    owner = WorkUnit.create!(
      work_intent: intent,
      kind: "initial",
      state: "queued",
      repository: repository,
      scope_type: "job",
      scope_id: job.id
    )

    allow(WorkUnits::Ownership).to receive(:active_for_job_kind?).and_call_original
    allow(WorkUnits::Ownership).to receive(:active_for_job_kind?).with(job, "initial").and_return(false)
    allow(WorkUnits::Ownership).to receive(:active_unit_for_dedup_key).and_call_original
    allow(WorkUnits::Ownership).to receive(:active_unit_for_dedup_key).with("job:#{job.id}:initial").and_return(nil, owner)
    stub_const("WorkUnits::Launcher::ACTIVE_DEDUP_OWNER_LOOKUP_DELAY", 0)
    workflow_count = job.workflows.count

    expect {
      prerequisite.update!(closure_reason: "pr_merged")
      prerequisite.close!
    }.to change { job.reload.state }.from("blocked_by_epic").to("queued")

    expect(job.workflows.count).to eq(workflow_count)
    expect(epic.reload).to be_in_progress
    expect(WorkUnit.where(kind: "initial", scope_type: "job", scope_id: job.id)).to contain_exactly(owner)
  end

  it "does not release child Jobs when starting an Epic with unsatisfied EpicDependency records" do
    blocker = described_class.create!(user: user, repository: repository, title: "Blocker", state: "in_progress")
    epic = described_class.create!(user: user, repository: repository, title: "Gated", state: "in_progress")
    EpicDependency.create!(epic: epic, depends_on_epic: blocker, derived: false)
    job = Factories.job_record(
      user: user, repository: repository, epic: epic, kind: "direct",
      issue_number: nil, issue_title: "Gated work", issue_body: "Do the gated work",
      state: "blocked_by_epic"
    )

    expect(job.workflows).to be_empty

    epic.unblock_child_jobs!

    expect(job.reload).to be_blocked_by_epic
    expect(job.workflows).to be_empty
  end

  context "with Depends-on refs in description" do
    it "creates an EpicDependency for a same-repository GitHub issue reference" do
      prerequisite = described_class.create!(
        user: user,
        repository: repository,
        title: "Universal dashboard",
        github_issue_url: "https://github.com/acme/widgets/issues/534"
      )

      epic = described_class.create!(
        user: user,
        repository: repository,
        title: "Workflows as a third subject",
        github_issue_url: "https://github.com/acme/widgets/issues/535",
        description: "Depends-on: #534"
      )

      expect(epic.depends_on_epics).to contain_exactly(prerequisite)
      expect(epic.dependencies.first).not_to be_derived
      expect(epic.pending_epic_dependency_refs).to eq([])
    end

    it "creates an EpicDependency for a bare same-repository GitHub issue number" do
      prerequisite = described_class.create!(
        user: user,
        repository: repository,
        title: "Universal dashboard",
        github_issue_url: "https://github.com/acme/widgets/issues/534"
      )

      epic = described_class.create!(
        user: user,
        repository: repository,
        title: "Workflows as a third subject",
        github_issue_url: "https://github.com/acme/widgets/issues/535",
        description: "Depends-on: 534"
      )

      expect(epic.depends_on_epics).to contain_exactly(prerequisite)
      expect(epic.pending_epic_dependency_refs).to eq([])
    end

    it "creates dependencies for cross-repository references, comma-separated refs, and synonyms" do
      other_repository = Factories.repository(user: user, owner: "acme", name: "api")
      same_repo_blocker = described_class.create!(
        user: user,
        repository: repository,
        title: "Same repo blocker",
        github_issue_url: "https://github.com/acme/widgets/issues/10"
      )
      cross_repo_blocker = described_class.create!(
        user: user,
        repository: other_repository,
        title: "Cross repo blocker",
        github_issue_url: "https://github.com/acme/api/issues/11"
      )
      synonym_blocker = described_class.create!(
        user: user,
        repository: repository,
        title: "Synonym blocker",
        github_issue_url: "https://github.com/acme/widgets/issues/12"
      )

      epic = described_class.create!(
        user: user,
        repository: repository,
        title: "Dependent",
        github_issue_url: "https://github.com/acme/widgets/issues/13",
        description: "Depends on: #10, acme/api#11\nBlocked-by: #12"
      )

      expect(epic.depends_on_epics).to contain_exactly(same_repo_blocker, cross_repo_blocker, synonym_blocker)
    end

    it "stores unresolved references and resolves them when the target Epic is later ingested" do
      epic = described_class.create!(
        user: user,
        repository: repository,
        title: "Dependent",
        github_issue_url: "https://github.com/acme/widgets/issues/535",
        description: "Depends-on: #534"
      )

      expect(epic.dependencies).to be_empty
      expect(epic.pending_epic_dependency_refs).to eq([
        {
          "owner" => "acme",
          "repo" => "widgets",
          "number" => 534,
          "github_issue_url" => "https://github.com/acme/widgets/issues/534"
        }
      ])

      prerequisite = described_class.create!(
        user: user,
        repository: repository,
        title: "Universal dashboard",
        github_issue_url: "https://github.com/acme/widgets/issues/534"
      )

      expect(epic.reload.depends_on_epics).to contain_exactly(prerequisite)
      expect(epic.pending_epic_dependency_refs).to eq([])
    end

    it "logs and skips parsed dependencies rejected by cycle validation" do
      first = described_class.create!(
        user: user, repository: repository, title: "First", description: "Depends-on: #2",
        github_issue_url: "https://github.com/acme/widgets/issues/1"
      )
      expect(first.pending_epic_dependency_refs).to be_present
      allow(Rails.logger).to receive(:warn).and_call_original

      second = described_class.create!(
        user: user, repository: repository, title: "Second", description: "Depends-on: #1",
        github_issue_url: "https://github.com/acme/widgets/issues/2"
      )

      expect(second.depends_on_epics).to contain_exactly(first)
      expect(first.reload.depends_on_epics).to be_empty
      expect(first.pending_epic_dependency_refs).to be_empty
      expect(Rails.logger).to have_received(:warn).with(a_string_including("acme/widgets#2"))
    end
  end

  it "keeps ready to in_progress manual and unblocks queued child workflows when started" do
    epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
    job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)

    expect(job).not_to be_dependencies_satisfied
    expect(workflow.first_step.runs).to be_empty

    expect {
      epic.start!
    }.to change { epic.state }.from("ready").to("in_progress")
      .and change(Run, :count).by(1)

    expect(job.reload).to be_queued
    expect(workflow.first_step.runs.first).to be_queued
  end

  describe "#override_state!" do
    it "claims an unclaimed Epic for the acting operator when force-started" do
      actor = Factories.user(email_address: "operator@example.com")
      epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")

      expect {
        epic.override_state!("in_progress", actor: actor)
      }.to change { epic.reload.owner_user }.from(nil).to(actor)

      expect(epic.owner_user).not_to eq(user)
    end
  end

  describe "#start_implementing!" do
    it "starts a ready Epic through the AASM graph and dispatches held child Jobs" do
      epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
      job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")

      expect(epic.may_start_implementing?(actor: user)).to be(true)
      expect {
        epic.start_implementing!(actor: user)
      }.to change { epic.reload.state }.from("ready").to("in_progress")
        .and change(Run, :count).by(1)

      expect(job.reload).to be_queued
      expect(epic.owner_user).to eq(user)
    end

    it "starts a backlog Epic directly" do
      epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
      job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")
      epic.move_to_backlog!

      expect {
        epic.start_implementing!(actor: user)
      }.to change { epic.reload.state }.from("backlog").to("in_progress")

      expect(job.reload).to be_queued
    end

    it "refuses a jobless backlog Epic" do
      epic = described_class.create!(user: user, repository: repository, title: "Planless", state: "backlog")

      expect(epic.may_start_implementing?(actor: user)).to be(false)
      expect {
        epic.start_implementing!(actor: user)
      }.to raise_error(Epic::NotStartable, I18n.t!("api.epics.start_children_empty"))

      expect(epic.reload).to be_backlog
      expect(epic.releases_jobs_for_execution?).to be(false)
    end

    it "refuses a jobless ready Epic" do
      epic = described_class.create!(user: user, repository: repository, title: "Planless", state: "ready")

      expect(epic.may_start_implementing?(actor: user)).to be(false)
      expect {
        epic.start_implementing!(actor: user)
      }.to raise_error(Epic::NotStartable, I18n.t!("api.epics.start_children_empty"))

      expect(epic.reload).to be_ready
    end

    it "releases dependency-gated children without starting their Runs" do
      epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 19, state: "queued")
      job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")

      expect {
        epic.start_implementing!(actor: user)
      }.not_to change(Run, :count)

      expect(job.reload).to be_queued
      expect(job.workflows.queued.count).to eq(1)
    end

    it "is idempotent for an Epic that is already in progress" do
      epic = described_class.create!(user: user, repository: repository, title: "Already started", state: "in_progress")

      expect { epic.start_implementing!(actor: user) }.not_to change { epic.reload.state }
    end

    it "refuses done and archived Epics" do
      %w[done archived].each do |state|
        epic = described_class.create!(user: user, repository: repository, title: "No start from #{state}", state: "ready")
        Factories.job_record(repository: repository, epic: epic, issue_number: epic.id, state: "blocked_by_epic")
        expect(epic.reload.may_start_implementing?(actor: user)).to be(true)
        epic.update!(state: state)

        expect(epic.may_start_implementing?(actor: user)).to be(false)
        expect {
          epic.start_implementing!(actor: user)
        }.to raise_error(Epic::NotStartable, I18n.t!("api.epics.not_startable", state: state))
        expect(epic.reload.state).to eq(state)
      end
    end

    it "refuses Epics claimed by another user but lets the claimant start" do
      claimant = Factories.user(email_address: "claimant@example.com")
      epic = described_class.create!(
        user: user, repository: repository, title: "Claimed", state: "ready",
        owner: claimant, owner_user: claimant, claimed_at: Time.current
      )
      Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")

      expect(epic.may_start_implementing?(actor: user)).to be(false)
      expect {
        epic.start_implementing!(actor: user)
      }.to raise_error(Epic::NotStartable, I18n.t!("api.epics.start_claimed_by_other"))
      expect(epic.reload).to be_ready

      expect(epic.may_start_implementing?(actor: claimant)).to be(true)
      epic.start_implementing!(actor: claimant)
      expect(epic.reload).to be_in_progress
    end

    it "refuses product-owner actors" do
      product_owner = Factories.user(role: "product_owner")
      epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
      Factories.job_record(repository: repository, epic: epic, state: "blocked_by_epic")
      expect(epic.reload.may_start_implementing?(actor: user)).to be(true)

      expect(epic.may_start_implementing?(actor: product_owner)).to be(false)
      expect {
        epic.start_implementing!(actor: product_owner)
      }.to raise_error(Epic::NotStartable, I18n.t!("api.epics.product_owner_forbidden"))
      expect(epic.reload).to be_ready
    end

    it "still refuses a jobless backlog Epic when dependencies are unfinished" do
      blocker = described_class.create!(user: user, repository: repository, title: "Pave the road first", state: "backlog")
      epic = described_class.create!(user: user, repository: repository, title: "Raise the forum", state: "backlog")
      epic.dependencies.create!(depends_on_epic: blocker)

      expect(epic.may_start_implementing?(actor: user)).to be(false)
      expect {
        epic.start_implementing!(actor: user)
      }.to raise_error(Epic::NotStartable, I18n.t!("api.epics.start_children_empty"))
      expect(epic.reload).to be_backlog
      expect(epic.releases_jobs_for_execution?).to be(false)
    end

    it "records start intent with unfinished Epic dependencies and keeps held children blocked" do
      blocker = described_class.create!(user: user, repository: repository, title: "Pave the road first", state: "in_progress")
      epic = described_class.create!(user: user, repository: repository, title: "Raise the forum", state: "ready")
      child = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")
      epic.dependencies.create!(depends_on_epic: blocker)

      expect(epic.may_start_implementing?(actor: user)).to be(true)
      expect {
        epic.start_implementing!(actor: user)
      }.not_to change(Run, :count)

      expect(epic.reload).to be_in_progress
      expect(child.reload).to be_blocked_by_epic
    end

    it "names every unfinished dependency, including Job-target dependencies" do
      blocker = described_class.create!(user: user, repository: repository, title: "Pave the road first", state: "backlog")
      prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 19, state: "queued")
      epic = described_class.create!(user: user, repository: repository, title: "Raise the forum", state: "backlog")
      Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")
      epic.dependencies.create!(depends_on_epic: blocker)
      epic.dependencies.create!(depends_on_job: prerequisite)

      expect(epic.unfinished_dependency_names).to contain_exactly("Pave the road first", prerequisite.slug)
      expect { epic.start_implementing!(actor: user) }.to change { epic.reload.state }.to("in_progress")
    end

    it "becomes startable once the blocking Epic completes" do
      blocker = described_class.create!(user: user, repository: repository, title: "Pave the road first", state: "backlog")
      epic = described_class.create!(user: user, repository: repository, title: "Raise the forum", state: "ready")
      Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")
      epic.move_to_backlog!
      epic.dependencies.create!(depends_on_epic: blocker)

      expect(epic.may_start_implementing?(actor: user)).to be(true)

      blocker.override_state!("done")

      expect(epic.reload.may_start_implementing?(actor: user)).to be(true)
      epic.start_implementing!(actor: user)
      expect(epic.reload).to be_in_progress
    end

    it "refuses a backlog Epic whose child Jobs are still awaiting confirmation" do
      epic = described_class.create!(user: user, repository: repository, title: "Raise the forum", state: "backlog")
      # Attach the triaging child without firing Job callbacks: the factory's
      # create-closed-then-flip dance would auto_ready the Epic in between.
      unconfirmed = Factories.job_record(user: user, repository: repository, issue_number: 21, state: "triaging")
      unconfirmed.update_columns(epic_id: epic.id)

      expect(epic.reload).to be_backlog
      expect(epic.may_start_implementing?(actor: user)).to be(false)
      expect {
        epic.start_implementing!(actor: user)
      }.to raise_error(Epic::NotStartable, I18n.t!("api.epics.start_children_unconfirmed"))
      expect(epic.reload).to be_backlog
      expect(unconfirmed.reload.state).to eq("triaging")
    end
  end

  it "allows ready Epics to move back to backlog without starting child Jobs" do
    epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
    job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")

    expect {
      expect {
        epic.move_to_backlog!
      }.to change { epic.reload.state }.from("ready").to("backlog")
    }.not_to change(Run, :count)

    expect(job.reload).to be_blocked_by_epic
  end

  it "auto-instantiates and starts workflows for direct child Jobs on epic.start!" do
    epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
    job = Factories.job_record(
      user: user, repository: repository, epic: epic,
      kind: "direct", issue_number: nil, issue_title: "t", issue_body: "build the thing",
      state: "blocked_by_epic"
    )

    expect(job.workflows).to be_empty

    expect {
      epic.start!
    }.to change { job.reload.state }.from("blocked_by_epic").to("queued")
      .and change { job.workflows.count }.by(1)
      .and change { job.runs.count }.by(1)

    expect(job.workflows.first.trigger_kind).to eq("initial")
    expect(job.runs.first.prompt).to include("build the thing")
  end

  it "does not let product owners advance Epics to ready or in-progress through guarded transitions" do
    product_owner = Factories.user(role: "product_owner")
    epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
    Factories.job_record(user: user, repository: repository, epic: epic, state: "blocked_by_epic")

    epic.move_to_backlog!

    expect(epic.auto_ready!(actor: product_owner)).to be false
    expect(epic.reload).to be_backlog

    expect {
      epic.override_state!("in_progress", actor: product_owner)
    }.to raise_error(ArgumentError)

    epic.update!(state: "ready")
    expect(epic.start!(actor: product_owner)).to be false
    expect(epic.reload).to be_ready
  end

  it "releases child Jobs from the Epic block without starting them while Job dependencies are unsatisfied" do
    epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 19, state: "queued")
    job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")
    JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")

    expect {
      expect {
        epic.start!
      }.to change { job.reload.state }.from("blocked_by_epic").to("queued")
    }.not_to change(Run, :count)

    expect(job.workflows.queued.count).to eq(1)
  end

  it "restores child Epic blocks on override rollback when child Jobs have not started running" do
    epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
    job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")

    epic.start!
    run = job.reload.runs.first

    expect {
      epic.override_state!("ready")
    }.to change { job.reload.state }.from("queued").to("blocked_by_epic")

    expect(run.reload).to be_cancelled
    expect(job.workflows.first).to be_cancelled

    expect {
      epic.override_state!("in_progress")
    }.to change { job.reload.state }.from("blocked_by_epic").to("queued")
      .and change(Run, :count).by(1)
  end

  it "allows in-progress Epics to move back to ready and restores child Epic blocks" do
    epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
    job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")

    epic.start!
    run = job.reload.runs.first

    expect {
      epic.unstart!
    }.to change { epic.reload.state }.from("in_progress").to("ready")
      .and change { job.reload.state }.from("queued").to("blocked_by_epic")

    expect(run.reload).to be_cancelled
    expect(job.workflows.first).to be_cancelled
  end

  it "does not cancel normal legacy child workflows when restoring Epic blocks" do
    epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
    job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "queued")
    legacy_workflow = Workflow.create!(job: job, trigger_kind: "initial", agent_provider: "claude", priority: "medium")

    expect {
      job.restore_epic_block_if_not_started!
    }.to change { job.reload.state }.from("queued").to("blocked_by_epic")

    expect(legacy_workflow.reload).to be_queued
  end

  it "still cancels historical replay workflows when restoring Epic blocks" do
    epic = described_class.create!(user: user, repository: repository, title: "Launch", state: "ready")
    job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "queued")
    replay_workflow = Workflow.create!(job: job, trigger_kind: "replay", agent_provider: "claude", priority: "medium")
    attach_work_unit(replay_workflow)

    expect {
      job.restore_epic_block_if_not_started!
    }.to change { job.reload.state }.from("queued").to("blocked_by_epic")

    expect(replay_workflow.reload).to be_cancelled
  end

  it "archives Epics, stamps archived_at, and closes child Jobs with epic_archived reason" do
    epic = described_class.create!(user: user, repository: repository, title: "Retire", state: "ready")
    job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")
    epic.start!
    run = job.reload.runs.first

    freeze_time do
      expect {
        epic.archive!
      }.to change { epic.reload.state }.from("in_progress").to("archived")
        .and change { job.reload.state }.from("queued").to("closed")

      expect(epic.archived_at).to eq(Time.current)
    end

    expect(job.reload.closure_reason).to eq("epic_archived")
    expect(run.reload).to be_cancelled
    expect(job.workflows.first).to be_cancelled
  end

  it "cancels WorkUnit-owned child workflows when the Epic is archived" do
    epic = described_class.create!(user: user, repository: repository, title: "Retire train", state: "in_progress")
    owner = Factories.job_record(user: user, repository: repository, issue_number: 24, epic: epic, state: "running")
    member = Factories.job_record(user: user, repository: repository, issue_number: 25, epic: epic, state: "running")
    workflow = Workflow.create!(
      job: owner,
      trigger_kind: "merge_train",
      state: "running",
      started_at: 5.minutes.ago
    )
    intent = WorkIntent.create!(
      kind: "merge_train",
      state: "requested",
      repository: repository,
      scope_type: "epic",
      scope_id: epic.id,
      actor: user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "merge_train",
      state: "running",
      repository: repository,
      scope_type: "epic",
      scope_id: epic.id,
      workflow: workflow
    )
    unit.work_unit_members.create!(job: owner, role: "primary")
    unit.work_unit_members.create!(job: member, role: "member")

    epic.archive!

    expect(owner.reload.closure_reason).to eq("epic_archived")
    expect(member.reload.closure_reason).to eq("epic_archived")
    expect(workflow.reload).to be_cancelled
    expect(unit.reload).to be_cancelled
  end

  it "closes child Jobs in any open state when the Epic is archived" do
    epic = described_class.create!(user: user, repository: repository, title: "Mothball", state: "ready")
    queued_job = Factories.job_record(user: user, repository: repository, issue_number: 21, epic: epic, state: "queued")
    triaging_job = Factories.job_record(user: user, repository: repository, issue_number: 22, epic: epic, state: "triaging")
    blocked_job = Factories.job_record(user: user, repository: repository, issue_number: 23, epic: epic, state: "blocked_by_epic")
    already_closed = Factories.job_record(user: user, repository: repository, issue_number: 24, epic: epic)
    already_closed.update!(closure_reason: "pr_merged")
    already_closed.close!

    epic.archive!

    expect(queued_job.reload).to be_closed
    expect(queued_job.closure_reason).to eq("epic_archived")
    expect(triaging_job.reload).to be_closed
    expect(triaging_job.closure_reason).to eq("epic_archived")
    expect(blocked_job.reload).to be_closed
    expect(blocked_job.closure_reason).to eq("epic_archived")
    expect(already_closed.reload.closure_reason).to eq("pr_merged")
  end

  it "auto-completes in-progress Epics when all child Jobs are merged" do
    epic = described_class.create!(user: user, repository: repository, title: "Ship", state: "in_progress")
    first_job = child_job(epic: epic, number: 30)
    last_job = child_job(epic: epic, number: 31)

    freeze_time do
      first_job.update!(closure_reason: "pr_merged")
      first_job.close!

      expect {
        last_job.update!(closure_reason: "external_pr_merged")
        last_job.close!
      }.to change { epic.reload.state }.from("in_progress").to("done")
      expect(epic.done_at).to eq(Time.current)
    end
  end

  it "treats no_changes child Jobs as complete" do
    epic = described_class.create!(user: user, repository: repository, title: "Already shipped", state: "in_progress")
    child_job(epic: epic, number: 32, closure_reason: "not_needed")

    expect(epic).to be_complete
  end

  it "auto-completes in-progress Epics with mixed merged and no_changes child Jobs" do
    epic = described_class.create!(user: user, repository: repository, title: "Mixed landing", state: "in_progress")
    merged_job = child_job(epic: epic, number: 33)
    no_changes_job = child_job(epic: epic, number: 34)

    freeze_time do
      merged_job.update!(closure_reason: "pr_merged")
      merged_job.close!

      expect {
        no_changes_job.update!(closure_reason: "not_needed")
        no_changes_job.close!
      }.to change { epic.reload.state }.from("in_progress").to("done")
      expect(epic.done_at).to eq(Time.current)
    end
  end

  it "blocks invalid AASM transitions but allows documented operator overrides" do
    epic = described_class.create!(user: user, repository: repository, title: "Escape hatch")

    expect(epic.may_auto_complete?).to be false
    expect {
      epic.auto_complete!
    }.not_to change { epic.reload.state }

    freeze_time do
      epic.override_state!("done")
      expect(epic.reload.state).to eq("done")
      expect(epic.done_at).to eq(Time.current)
    end
  end

  it "allows operator override into archived and closes child Jobs" do
    epic = described_class.create!(user: user, repository: repository, title: "Archive override", state: "ready")
    job = Factories.job_record(user: user, repository: repository, issue_number: 20, epic: epic, state: "blocked_by_epic")
    epic.start!

    freeze_time do
      expect {
        epic.override_state!("archived")
      }.to change { job.reload.state }.from("queued").to("closed")

      expect(epic.reload).to be_archived
      expect(epic.archived_at).to eq(Time.current)
    end

    expect(job.reload.closure_reason).to eq("epic_archived")
  end

  it "auto-reopens a recently done Epic when a new Job is assigned to it" do
    chat = ChatSession.create!(user: user, repository: repository)
    origin = chat.messages.create!(role: "assistant", content: { "text" => "Epic planning." })
    origin.bookmarks.create!(kind: "epic_origin", label: "Epic planning")

    epic = described_class.create!(user: user, repository: repository, title: "Recent")
    chat.chat_attachments.create!(attachable: epic)
    epic.update!(state: "done", done_at: 5.days.ago)

    job = Job.create!(user: user, repository: repository, issue_number: 501, epic: epic)

    expect(job.reload.epic).to eq(epic)
    expect(epic.reload).to be_in_progress
    expect(chat.messages.where(role: "system").last.content["text"]).to include(job.slug)
  end

  it "leaves stale done Epic matches unattached and suggests an operator confirmation" do
    chat = ChatSession.create!(user: user, repository: repository)
    origin = chat.messages.create!(role: "assistant", content: { "text" => "Epic planning." })
    origin.bookmarks.create!(kind: "epic_origin", label: "Epic planning")

    epic = described_class.create!(user: user, repository: repository, title: "Ancient")
    chat.chat_attachments.create!(attachable: epic)
    epic.update!(state: "done", done_at: 60.days.ago)

    job = Job.create!(user: user, repository: repository, issue_number: 502, epic: epic)

    expect(job.reload.epic).to be_nil
    expect(epic.reload).to be_done
    expect(chat.messages.where(role: "system").last.content["text"]).to eq(
      "This new issue resembles closed #{epic.slug}; reopen and attach?"
    )
    expect(chat.pending_actions.last).to have_attributes(
      action: "reopen_epic_and_attach_job",
      payload: {
        "confidence" => "low",
        "epic_id" => epic.id,
        "job_id" => job.id
      }
    )
  end

  it "handles stale done Epic assignment on an existing Job" do
    chat = ChatSession.create!(user: user, repository: repository)
    origin = chat.messages.create!(role: "assistant", content: { "text" => "Epic planning." })
    origin.bookmarks.create!(kind: "epic_origin", label: "Epic planning")

    epic = described_class.create!(user: user, repository: repository, title: "Old map")
    chat.chat_attachments.create!(attachable: epic)
    epic.update!(state: "done", done_at: 60.days.ago)
    job = Job.create!(user: user, repository: repository, issue_number: 505)

    job.update!(epic: epic)

    expect(job.reload.epic).to be_nil
    expect(chat.pending_actions.last.payload).to include(
      "epic_id" => epic.id,
      "job_id" => job.id
    )
  end

  it "honors the user's configured Epic reopen window" do
    user.update!(epic_reopen_window: 90)
    epic = described_class.create!(user: user, repository: repository, title: "Still recent")
    epic.update!(state: "done", done_at: 60.days.ago)

    job = Job.create!(user: user, repository: repository, issue_number: 503, epic: epic)

    expect(job.reload.epic).to eq(epic)
    expect(epic.reload).to be_in_progress
  end

  it "does not detach an already-attached stale done Epic on unrelated Job saves" do
    epic = described_class.create!(user: user, repository: repository, title: "Historical")
    epic.update!(state: "done", done_at: 60.days.ago)
    job = Job.create!(user: user, repository: repository, issue_number: 504)
    job.update_columns(epic_id: epic.id)

    expect {
      job.update!(issue_title: "Still attached")
    }.not_to change { job.reload.epic_id }
  end

  describe "user_is_repository_member validation" do
    it "rejects an Epic when the creator has no membership on the target repository" do
      repository # create the repository owner first: the first user becomes the bootstrap admin
      outsider = Factories.user(email_address: "outsider@example.com")
      epic = Epic.new(user: outsider, repository: repository, title: "Uninvited")

      expect(epic).not_to be_valid
      expect(epic.errors[:repository]).to be_present
    end

    it "accepts an Epic when the creator is a collaborator member" do
      collaborator = Factories.user(email_address: "collab@example.com")
      repository.repository_memberships.create!(user: collaborator, role: "read")

      epic = Epic.new(user: collaborator, repository: repository, title: "Invited collaborator work")

      expect(epic).to be_valid
    end

    it "accepts an Epic when the creator is the owner member" do
      epic = Epic.new(user: user, repository: repository, title: "Owner work")

      expect(epic).to be_valid
    end
  end

  describe ".accessible_to" do
    it "includes Epics on repositories where the user has direct membership" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "other", name: "private")
      my_epic = Factories.epic(user: user, repository: repository)
      other_epic = Factories.epic(user: other_user, repository: other_repo)

      result = described_class.accessible_to(user)
      expect(result).to include(my_epic)
      expect(result).not_to include(other_epic)
    end

    it "includes Epics on upstream repos of repositories the user is a member of" do
      upstream_user = Factories.user(email_address: "upstream@example.com")
      upstream = Factories.repository(user: upstream_user, owner: "upstream", name: "lib")
      Factories.repository(user: user, owner: "acme", name: "lib-fork", upstream_repository: upstream)
      upstream_epic = Factories.epic(user: upstream_user, repository: upstream)

      expect(described_class.accessible_to(user)).to include(upstream_epic)
    end

    it "includes Epics on repositories where the user is a collaborator" do
      owner = Factories.user(email_address: "owner@example.com")
      shared_repo = Factories.repository(user: owner, owner: "shared", name: "code")
      shared_repo.repository_memberships.create!(user: user, role: "read")
      shared_epic = Factories.epic(user: owner, repository: shared_repo)

      expect(described_class.accessible_to(user)).to include(shared_epic)
    end
  end

  describe ".non_terminal" do
    it "includes backlog/ready/in_progress Epics and excludes done/archived" do
      backlog = described_class.create!(user: user, repository: repository, title: "Backlog", state: "backlog")
      ready = described_class.create!(user: user, repository: repository, title: "Ready", state: "ready")
      in_progress = described_class.create!(user: user, repository: repository, title: "In progress", state: "in_progress")
      done = described_class.create!(user: user, repository: repository, title: "Done", state: "done")
      archived = described_class.create!(user: user, repository: repository, title: "Archived", state: "archived")

      result = described_class.non_terminal
      expect(result).to include(backlog, ready, in_progress)
      expect(result).not_to include(done, archived)
    end
  end

  describe ".search" do
    it "matches on title text" do
      epic = described_class.create!(user: user, repository: repository, title: "Fix the flaky deploy spec")
      expect(described_class.search("flaky deploy").pluck(:id)).to include(epic.id)
    end

    it "matches on description text" do
      epic = described_class.create!(user: user, repository: repository, title: "Unrelated title", description: "The Kubernetes worker pods keep restarting.")
      expect(described_class.search("Kubernetes worker").pluck(:id)).to include(epic.id)
    end

    it "returns no matches for an unrelated query" do
      described_class.create!(user: user, repository: repository, title: "Unrelated title")
      expect(described_class.search("nonexistent-term-xyz")).to be_empty
    end

    it "returns every record for a blank query" do
      epic = described_class.create!(user: user, repository: repository, title: "Any title")
      expect(described_class.search("").pluck(:id)).to include(epic.id)
    end

    it "returns every record for a nil query" do
      epic = described_class.create!(user: user, repository: repository, title: "Any title")
      expect(described_class.search(nil).pluck(:id)).to include(epic.id)
    end
  end

  describe "standalone reconciliation cleanup" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }

    def make_epic(state: "ready", **attrs)
      described_class.create!(user: user, repository: repository, title: "Recon Epic",
                               state: "backlog", **attrs).tap do |e|
        e.update_columns(state: state) if state != "backlog"
      end
    end

    def add_child(epic, number:, state: "queued")
      Factories.job_record(user: user, repository: repository, epic: epic,
                           issue_number: number, state: state)
    end

    def add_job_dependency(job, depends_on_job)
      JobDependency.create!(
        job: job,
        depends_on_job: depends_on_job,
        source: "manual",
        created_by_user: user
      )
    end

    it "does not create a standalone reconciliation Job when the Epic starts with sibling Jobs" do
      epic = make_epic(state: "ready")
      sibling1 = add_child(epic, number: 1)
      sibling2 = add_child(epic, number: 2)
      add_job_dependency(sibling2, sibling1)

      expect { epic.start!(actor: user) }
        .not_to change { epic.reload.jobs.where("issue_title LIKE ?", "Reconciliation:%").count }
      expect(epic.jobs.where("issue_title LIKE ?", "Reconciliation:%")).to be_empty
    end

    it "does not add fan-in dependencies through a reconciliation Job" do
      epic = make_epic(state: "ready")
      sibling1 = add_child(epic, number: 1)
      sibling2 = add_child(epic, number: 2)

      epic.start!(actor: user)

      expect(JobDependency.where(depends_on_job_id: [ sibling1.id, sibling2.id ])).to be_empty
    end

    it "work_jobs returns every child Job without legacy reconciliation filtering" do
      epic = make_epic(state: "ready")
      sibling1 = add_child(epic, number: 1)
      sibling2 = add_child(epic, number: 2)
      legacy = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: nil, kind: "direct", issue_title: "Reconciliation: Recon Epic")
      epic.reload

      work_ids = epic.work_jobs.pluck(:id).sort
      expect(work_ids).to contain_exactly(sibling1.id, sibling2.id, legacy.id)
    end

    it "child job created under a claimed epic inherits owner_user_id" do
      epic = make_epic(state: "in_progress")
      epic.update!(owner_user: user)

      job = user.jobs.create!(repository: repository, epic: epic, kind: "direct", issue_title: "Standalone task")

      expect(job.owner_user_id).to eq(user.id)
    end

    it "child job created under an unclaimed epic leaves owner_user_id nil" do
      epic = make_epic(state: "in_progress")
      expect(epic.owner_user_id).to be_nil

      job = user.jobs.create!(repository: repository, epic: epic, kind: "direct", issue_title: "Standalone task")

      expect(job.owner_user_id).to be_nil
    end
  end
end
