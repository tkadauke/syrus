require "rails_helper"

RSpec.describe ChatEpicProposalMaterializer do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def epic_proposal
    chat_session.proposals.create!(
      slug: "m3",
      title: "M3 proposals",
      body: "Group cards.",
      kind: "epic",
      repository: repository
    )
  end

  def child_for(proposal, slug)
    proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: slug,
      title: slug.titleize,
      body: "Build #{slug}.",
      repository: repository
    )
  end

  def depend_on(proposal, dependency)
    ChatProposalDependency.create!(proposal: proposal, depends_on: dependency)
  end

  def stub_deployment_stage(name = "staging")
    stage = SyrusYml::DeploymentStage.new(name: name, label: name.titleize, tag: name, tag_pattern: nil)
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
    )
  end

  def whiteboard_snapshot(chat_session:)
    Whiteboard::Snapshot.create!(
      chat_session: chat_session,
      name: "Child mockup",
      scene_json: { "elements" => [{ "id" => "mockup-element" }], "appState" => {} },
      snapshot_kind: "manual",
      element_count: 1
    )
  end

  it "keeps filed Epic IDs intact when a legacy Epic slug matches a numeric token" do
    token = "epic:#{Factories.epic(user: user, repository: repository).id}"
    legacy = epic_proposal
    legacy.update_column(:slug, token)
    child_for(legacy, "publish")
    downstream = chat_session.proposals.create!(kind: "epic", slug: "client", title: "Client", body: "Build.",
      epic_depends_on_tokens: JSON.generate([ token ]))

    described_class.new(user: user).file!(legacy)

    expect(downstream.reload.epic_dependency_tokens).to eq([ token ])
  end

  it "checks visibility once per owner and loads existing Job edges together across waiting Epics" do
    card = child_for(epic_proposal, "api")
    epics = Array.new(3) { Factories.epic(user: user, repository: repository) }
    epics.each { |epic| EpicDependency.create!(epic: epic, unresolved_chat_proposal: card, satisfaction_mode: "landed") }
    job = Factories.job_record(user: user, repository: repository)
    existing = EpicDependency.create!(epic: epics.first, depends_on_job: job, satisfaction_mode: "landed")
    card.update!(job: job, state: "confirmed")

    allow(Job).to receive(:visible_to).and_call_original
    lookups = []
    record = lambda do |event|
      sql = event.payload[:sql]
      lookups << sql if sql.match?(/SELECT .*FROM .epic_dependencies. WHERE .*depends_on_job_id. =/i)
    end
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") do
      ChatEpicProposalDependencyWirer.new(user: user).resolve_confirmed_proposal!(card)
    end

    expect(Job).to have_received(:visible_to).with(user).once
    expect(lookups.size).to eq(1)
    gates = EpicDependency.where(epic: epics)
    expect(gates).to include(existing)
    expect(gates.map(&:epic_id)).to match_array(epics.map(&:id))
    expect(gates).to all(have_attributes(depends_on_job: job, satisfaction_mode: "landed"))
  end

  it "resolves a whole-Epic landed requirement on another bundle's child exactly once" do
    publisher = chat_session.proposals.create!(slug: "publisher", title: "Publish", body: "Publish.", kind: "epic")
    api = child_for(publisher, "api")
    consumer = epic_proposal
    consumer.update!(dependency_requirements: [ { proposal_slug: api.slug, satisfaction_mode: "landed" } ])
    depend_on(consumer, api)
    child_for(consumer, "client")
    filer = described_class.new(user: user)
    epic = filer.file!(consumer).epic
    gate = epic.dependencies.sole
    expect(gate).to be_pending

    upstream = filer.file!(publisher).jobs.sole
    wirer = ChatEpicProposalDependencyWirer.new(user: user)
    wirer.resolve_confirmed_proposal!(api.reload)
    wirer.wire_for!(consumer.reload)
    expect(epic.dependencies.reload.sole).to eq(gate)
    expect(gate.reload).to have_attributes(depends_on_job: upstream, satisfaction_mode: "landed")
    upstream.update!(state: "closed", closure_reason: "pr_merged")
    expect(gate.reload).not_to be_dependency_succeeded
    upstream.update!(landed_sha: "a" * 40)
    expect(gate.reload).to be_dependency_succeeded
  end

  it "materializes the Epic, child Jobs, and sibling Job dependencies in one transaction" do
    proposal = epic_proposal
    prerequisite_epic = Factories.epic(user: user, repository: repository)
    prerequisite_job = Factories.job_record(user: user, repository: repository, issue_number: 7)
    proposal.update!(depends_on_job_ids: [ prerequisite_job.id ])
    schema = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "schema",
      title: "Schema",
      body: "Persist it.",
      repository: repository
    )
    ui = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "ui",
      title: "UI",
      body: "Render it.",
      repository: repository,
      depends_on_epic_ids: [ prerequisite_epic.id ]
    )
    ChatProposalDependency.create!(proposal: ui, depends_on: schema)

    result = described_class.new(user: user).file!(proposal)

    expect(result.epic).to have_attributes(title: "M3 proposals", repository: repository)
    expect(proposal.reload).to be_confirmed
    expect(proposal.epic).to eq(result.epic)
    expect(result.jobs.map(&:issue_title)).to contain_exactly("Schema", "UI")
    expect(result.jobs).to all(be_blocked_by_epic)
    expect(result.jobs).to all(have_attributes(epic: result.epic))
    expect(ui.reload.job.dependencies.first.depends_on_job).to eq(schema.reload.job)
    expect(ui.job.dependencies.map(&:depends_on_epic)).to include(prerequisite_epic)
    expect(result.epic.dependencies.map(&:depends_on_job)).to include(prerequisite_job)
    expect(chat_session.reload.attached_epics).to contain_exactly(result.epic)
    expect(chat_session.attached_jobs).to contain_exactly(*result.jobs)
  end

  it "copies the parent and child proposal proposers to the Epic and child Jobs" do
    proposer = Factories.user(email_address: "epic-proposer@example.com")
    proposal = epic_proposal
    proposal.update!(proposer: proposer)
    first = child_for(proposal, "foundation")
    second = child_for(proposal, "finish")
    first.update!(proposer: proposer)
    second.update!(proposer: proposer)
    depend_on(second, first)

    result = described_class.new(user: user).file!(proposal)

    expect(result.epic.proposer).to eq(proposer)
    expect(result.jobs.map(&:proposer)).to contain_exactly(proposer, proposer)
  end

  it "materializes a backlog-routed Epic bundle without starting child work" do
    proposal = epic_proposal
    proposal.update!(route_to_backlog: true)
    first = child_for(proposal, "foundation")
    second = child_for(proposal, "finish")
    depend_on(second, first)

    expect {
      @result = described_class.new(user: user).file!(proposal)
    }.to change(Epic, :count).by(1)
      .and change(Job, :count).by(2)
      .and change(JobDependency, :count).by(1)
      .and change(Workflow, :count).by(0)
      .and change(Run, :count).by(0)

    result = @result
    expect(result.epic).to be_backlog
    expect(result.jobs).to all(be_blocked_by_epic)
    expect(second.reload.job.dependencies.sole.depends_on_job).to eq(first.reload.job)
    expect(chat_session.reload.attached_epics).to include(result.epic)
    expect(chat_session.attached_jobs).to contain_exactly(*result.jobs)
  end

  it "materializes mixed child priorities" do
    proposal = epic_proposal
    urgent = child_for(proposal, "urgent").tap { |child| child.update!(priority: "urgent") }
    low = child_for(proposal, "low").tap { |child| child.update!(priority: "low") }
    depend_on(low, urgent)

    described_class.new(user: user).file!(proposal)

    expect(urgent.reload.job).to have_attributes(priority: "urgent")
    expect(low.reload.job).to have_attributes(priority: "low")
  end

  it "refuses to materialize pre-existing bundles for read-tier collaborators" do
    repository
    collaborator = Factories.user(email_address: "materializer-reader@example.com", admin: false)
    repository.repository_memberships.create!(user: collaborator, role: "read")
    collaborator_session = ChatSession.create!(user: collaborator, repository: repository)
    proposal = collaborator_session.proposals.create!(
      slug: "read-only-bundle",
      title: "Read-only bundle",
      body: "This proposal is visible but must not be filed.",
      kind: "epic",
      repository: repository
    )
    proposal.child_proposals.create!(
      chat_session: collaborator_session,
      slug: "read-only-child",
      title: "Read-only child",
      body: "This should not become a Job.",
      repository: repository
    )
    counts = {
      epics: Epic.count,
      jobs: Job.count,
      proposals_confirmed: ChatProposal.confirmed.count
    }

    expect {
      described_class.new(user: collaborator).file!(proposal)
    }.to raise_error(ArgumentError, /write access/)

    expect(Epic.count).to eq(counts.fetch(:epics))
    expect(Job.count).to eq(counts.fetch(:jobs))
    expect(ChatProposal.confirmed.count).to eq(counts.fetch(:proposals_confirmed))
    expect(proposal.reload).to be_proposed
  end

  it "keeps Epic child Jobs on the current materialization path even when a child proposal carries backlog route metadata" do
    proposal = epic_proposal
    child = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "child",
      title: "Child",
      body: "Build it.",
      repository: repository,
      route_to_backlog: true
    )

    result = described_class.new(user: user).file!(proposal)

    expect(child.reload.job).to eq(result.jobs.sole)
    expect(child.job).to be_blocked_by_epic
    expect(child.job).not_to be_backlog
  end

  it "rejects investigation intent on a bundled Epic's child proposal" do
    proposal = epic_proposal
    child = proposal.child_proposals.build(
      chat_session: chat_session,
      slug: "child",
      title: "Child",
      body: "Look into it.",
      repository: repository,
      investigation: true
    )

    expect(child).not_to be_valid
    expect(child.errors[:base]).to include(Job::INVESTIGATION_EPIC_ERROR)
  end

  it "attaches child proposal media to materialized child Jobs" do
    proposal = epic_proposal
    snapshot = whiteboard_snapshot(chat_session: chat_session)
    child = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "mockup-backed-child",
      title: "Mockup backed child",
      body: "Build it from the whiteboard reference.",
      repository: repository,
      media_ids: ["snapshot:#{snapshot.id}"]
    )

    result = described_class.new(user: user).file!(proposal)

    job = child.reload.job
    expect(job).to eq(result.jobs.sole)
    expect(job.job_attachments.count).to eq(1)
    attachment = job.job_attachments.first
    expect(attachment).to have_attributes(
      kind: "pending_snapshot",
      title: "Child mockup",
      source_url: "snapshot:#{snapshot.id}"
    )
    expect(attachment.content_cache).to include("mockup-element")
  end

  it "applies per-child provider overrides onto the materialized Jobs" do
    proposal = epic_proposal
    pinned = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "pinned",
      title: "Pinned",
      body: "Pin the implementation to Codex.",
      repository: repository,
      provider_setting: "codex"
    )
    defaulted = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "defaulted",
      title: "Defaulted",
      body: "No override.",
      repository: repository
    )
    depend_on(defaulted, pinned)

    result = described_class.new(user: user).file!(proposal)

    expect(result.jobs.size).to eq(2)
    expect(pinned.reload.job).to have_attributes(job_provider_setting: "codex", agent_provider: "codex")
    expect(defaulted.reload.job).to have_attributes(
      job_provider_setting: "default",
      agent_provider: user.agent_provider
    )
  end

  it "preserves explicit child planned execution on the materialized Job and initial Workflow" do
    target_epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    proposal = epic_proposal
    proposal.update!(target_epic: target_epic, title: target_epic.title)
    child = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "ios-simulator-child",
      title: "iOS simulator child",
      body: "Build the iOS simulator slice.",
      repository: repository,
      planned_execution_project_label: "iOS App",
      planned_execution_target_label: "//ios:app",
      planned_execution_capabilities: { os: [ "macos" ] },
      planned_execution_source: "explicit"
    )

    result = described_class.new(user: user).file!(proposal)

    expected = {
      "project_label" => "iOS App",
      "target_label" => "//ios:app",
      "capabilities" => { "os" => [ "macos" ] },
      "source" => "explicit"
    }
    job = child.reload.job
    expect(job).to eq(result.jobs.sole)
    expect(job.planned_execution_json).to eq(expected)
    expect(job.workflows.sole.planned_execution_json).to eq(expected)
  end

  it "keeps Linux as the default when an Epic child proposal omits planned execution" do
    target_epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    proposal = epic_proposal
    proposal.update!(target_epic: target_epic, title: target_epic.title)
    child = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "default-placement-child",
      title: "Default placement child",
      body: "Build the backend slice.",
      repository: repository
    )

    described_class.new(user: user).file!(proposal)

    expected = {
      "project_label" => nil,
      "target_label" => nil,
      "capabilities" => { "os" => [ "linux" ] },
      "source" => "defaulted"
    }
    job = child.reload.job
    expect(job.planned_execution_json).to eq(expected)
    expect(job.workflows.sole.planned_execution_json).to eq(expected)
  end

  it "copies goal provenance to a bundled Epic and its child Jobs" do
    goal = ChatGoal.create!(
      chat_session: chat_session,
      user: user,
      repository: repository,
      prompt: "Create a traceable bundle"
    )
    proposal = epic_proposal
    proposal.update!(
      chat_goal: goal,
      goal_prompt_snapshot: ChatProposal.goal_prompt_snapshot_for(goal)
    )
    schema = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "schema",
      title: "Schema",
      body: "Persist it.",
      repository: repository,
      chat_goal: goal,
      goal_prompt_snapshot: ChatProposal.goal_prompt_snapshot_for(goal)
    )
    ui = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "ui",
      title: "UI",
      body: "Render it.",
      repository: repository,
      chat_goal: goal,
      goal_prompt_snapshot: ChatProposal.goal_prompt_snapshot_for(goal)
    )
    depend_on(ui, schema)

    result = described_class.new(user: user).file!(proposal)

    expect(result.epic).to have_attributes(
      chat_goal_id: goal.id,
      goal_prompt_snapshot: include("prompt" => "Create a traceable bundle")
    )
    expect(result.jobs).to all(have_attributes(
      chat_goal_id: goal.id,
      goal_prompt_snapshot: include("prompt" => "Create a traceable bundle")
    ))
  end

  it "blocks child Jobs when an EpicDependency wired during file! is invisible to a stale association cache" do
    in_progress_epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    blocking_job = Factories.job_record(user: user, repository: repository, issue_number: 77)
    proposal = epic_proposal
    proposal.update!(target_epic: in_progress_epic, depends_on_job_ids: [ blocking_job.id ])
    proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "work",
      title: "Work",
      body: "Build it.",
      repository: repository
    )
    # Simulate stale cache: load the empty collection before file! wires the dep.
    proposal.target_epic.dependencies.load

    result = described_class.new(user: user).file!(proposal)

    expect(result.jobs).to all(be_blocked_by_epic)
  end

  it "materializes child Jobs under an existing target Epic without creating a new Epic" do
    target_epic = Factories.epic(user: user, repository: repository, title: "PO-authored backlog", state: "backlog")
    proposal = epic_proposal
    proposal.update!(target_epic: target_epic, title: target_epic.title, body: "Technically elaborated.")
    proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "child",
      title: "Build first slice",
      body: "Implement the first technical slice.",
      repository: repository
    )

    expect {
      @result = described_class.new(user: user).file!(proposal)
    }.not_to change(Epic, :count)

    result = @result
    expect(result.epic).to eq(target_epic)
    expect(proposal.reload).to be_confirmed
    expect(proposal.epic).to eq(target_epic)
    expect(result.jobs.sole.epic).to eq(target_epic)
    expect(chat_session.reload.attached_epics).to contain_exactly(target_epic)
  end

  it "does not duplicate attachments when confirmation is retried" do
    proposal = epic_proposal
    proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "child",
      title: "Child",
      body: "Build it.",
      repository: repository
    )
    materializer = described_class.new(user: user)

    materializer.file!(proposal)

    expect {
      expect {
        materializer.file!(proposal.reload)
      }.to raise_error(ArgumentError, /proposal is no longer proposed/)
    }.not_to change(ChatAttachment, :count)
  end

  it "does not create a duplicate Epic or child Job when confirmation uses a stale proposed record" do
    proposal = epic_proposal
    proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "child",
      title: "Child",
      body: "Build it.",
      repository: repository
    )
    stale_copy = ChatProposal.find(proposal.id)
    materializer = described_class.new(user: user)

    materializer.file!(proposal)

    expect(stale_copy).to be_proposed
    expect {
      expect {
        materializer.file!(stale_copy)
      }.to raise_error(ArgumentError, /proposal is no longer proposed/)
    }.to change(Epic, :count).by(0).and change(Job, :count).by(0)
  end

  it "materializes Epic dependencies from proposal slug tokens" do
    prerequisite = chat_session.proposals.create!(
      slug: "some-slug",
      title: "Prerequisite",
      body: "Do this first.",
      kind: "epic",
      repository: repository,
      epic: Factories.epic(user: user, repository: repository),
      state: "confirmed",
      filed_at: Time.current,
      confirmed_at: Time.current
    )
    proposal = epic_proposal
    proposal.update!(epic_depends_on_tokens: JSON.generate([ prerequisite.slug ]))
    proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "child",
      title: "Child",
      body: "Build it.",
      repository: repository
    )

    result = described_class.new(user: user).file!(proposal)

    expect(result.epic.reload.depends_on_epics).to contain_exactly(prerequisite.epic)
  end

  it "wires dependent confirmed Epic proposals when the upstream Epic is confirmed later" do
    dependent = epic_proposal
    dependent.update!(epic_depends_on_tokens: JSON.generate([ "upstream" ]))
    dependent.child_proposals.create!(
      chat_session: chat_session,
      slug: "dependent-child",
      title: "Dependent child",
      body: "Build it.",
      repository: repository
    )
    upstream = chat_session.proposals.create!(
      slug: "upstream",
      title: "Upstream",
      body: "Do this first.",
      kind: "epic",
      repository: repository
    )
    upstream.child_proposals.create!(
      chat_session: chat_session,
      slug: "upstream-child",
      title: "Upstream child",
      body: "Build it.",
      repository: repository
    )

    materializer = described_class.new(user: user)
    dependent_result = materializer.file!(dependent)
    upstream_result = materializer.file!(upstream)

    expect(dependent.reload.epic_depends_on_tokens).to eq(JSON.generate([ "epic:#{upstream_result.epic.id}" ]))
    expect(dependent_result.epic.reload.depends_on_epics).to contain_exactly(upstream_result.epic)
  end

  it "holds a dependent Epic's ready child Job blocked until an already-proposed upstream Epic confirms" do
    # Reproduces the exact ordering from the incident this regression test
    # guards: both proposal cards already exist in the chat session (the
    # upstream one just hasn't been confirmed yet) when the dependent Epic
    # is confirmed and immediately started -- the same "confirm & start"
    # action the chat UI performs by default.
    upstream = chat_session.proposals.create!(
      slug: "upstream",
      title: "Upstream",
      body: "Do this first.",
      kind: "epic",
      repository: repository
    )
    upstream.child_proposals.create!(
      chat_session: chat_session,
      slug: "upstream-child",
      title: "Upstream child",
      body: "Build it.",
      repository: repository
    )
    dependent = epic_proposal
    dependent.update!(epic_depends_on_tokens: JSON.generate([ "upstream" ]))
    dependent.child_proposals.create!(
      chat_session: chat_session,
      slug: "dependent-child",
      title: "Dependent child",
      body: "Build it.",
      repository: repository
    )

    materializer = described_class.new(user: user)
    dependent_result = materializer.file!(dependent)
    epic = dependent_result.epic
    job = dependent_result.jobs.first

    expect(job).to be_blocked_by_epic
    expect(epic.may_start_implementing?(actor: user)).to be(true)

    expect {
      epic.start_implementing!(actor: user)
    }.not_to change(Run, :count)

    expect(epic.reload).to be_in_progress
    expect(job.reload).to be_blocked_by_epic

    upstream_result = materializer.file!(upstream)

    # The unresolved token has now resolved into a real EpicDependency, but
    # a real Epic dependency isn't satisfied until the upstream Epic is
    # actually done -- confirming the proposal alone must not be enough to
    # release the held Job.
    expect(epic.reload.depends_on_epics).to contain_exactly(upstream_result.epic)
    expect(epic.may_start_implementing?(actor: user)).to be(false)
    expect(job.reload).to be_blocked_by_epic

    expect {
      upstream_result.epic.override_state!("done")
    }.to change { job.reload.state }.from("blocked_by_epic").to("queued")

    expect(epic.reload).to be_in_progress
  end

  it "materializes Epic dependencies from string-encoded Epic ids" do
    prerequisite = Factories.epic(user: user, repository: repository)
    proposal = epic_proposal
    proposal.update!(epic_depends_on_tokens: JSON.generate([ "epic:#{prerequisite.id}" ]))
    proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "child",
      title: "Child",
      body: "Build it.",
      repository: repository
    )

    result = described_class.new(user: user).file!(proposal)

    expect(result.epic.reload.depends_on_epics).to contain_exactly(prerequisite)
  end

  it "accepts a linear child Job chain under the default linear policy" do
    proposal = epic_proposal
    first = child_for(proposal, "first")
    second = child_for(proposal, "second")
    third = child_for(proposal, "third")
    depend_on(second, first)
    depend_on(third, second)

    result = described_class.new(user: user).file!(proposal)

    expect(result.jobs.map(&:issue_title)).to eq([ "First", "Second", "Third" ])
    expect(result.epic.epic_dependency_policy).to eq("linear")
    expect(second.reload.job.dependencies.map(&:depends_on_job)).to contain_exactly(first.reload.job)
    expect(third.reload.job.dependencies.map(&:depends_on_job)).to contain_exactly(second.reload.job)
  end

  it "accepts unordered child proposals when dependencies still form one chain" do
    proposal = epic_proposal
    third = child_for(proposal, "third")
    first = child_for(proposal, "first")
    second = child_for(proposal, "second")
    depend_on(second, first)
    depend_on(third, second)

    result = described_class.new(user: user).file!(proposal)

    expect(result.jobs.map(&:issue_title)).to eq([ "First", "Second", "Third" ])
  end

  it "rejects a redundant transitive sibling edge even though the chain is otherwise linear" do
    # EpicDependencyPolicy::Linear's proposal-graph check treats this as a
    # valid single chain (third is transitively ordered after first), but
    # JobDependency's own linear-chain validation counts direct edges: an
    # explicit third -> first edge on top of third -> second gives "third"
    # two same-epic upstream dependencies, which is a merge.
    proposal = epic_proposal
    first = child_for(proposal, "first")
    second = child_for(proposal, "second")
    third = child_for(proposal, "third")
    depend_on(second, first)
    depend_on(third, second)
    depend_on(third, first)

    expect {
      expect {
        described_class.new(user: user).file!(proposal)
      }.to raise_error(ActiveRecord::RecordInvalid, /Epic dependencies must form a single chain/)
    }.to change(Job, :count).by(0)
    expect(proposal.reload).to be_proposed
  end

  it "rejects fan-in child dependency graphs under the default linear policy" do
    proposal = epic_proposal
    left = child_for(proposal, "left")
    right = child_for(proposal, "right")
    merge = child_for(proposal, "merge")
    depend_on(merge, left)
    depend_on(merge, right)

    expect {
      described_class.new(user: user).file!(proposal)
    }.to raise_error(ArgumentError, /single chain.*left, right/)
    expect(proposal.reload).to be_proposed
  end

  it "rejects fan-out child dependency graphs under the default linear policy" do
    proposal = epic_proposal
    root = child_for(proposal, "root")
    left = child_for(proposal, "left")
    right = child_for(proposal, "right")
    depend_on(left, root)
    depend_on(right, root)

    expect {
      described_class.new(user: user).file!(proposal)
    }.to raise_error(ArgumentError, /single chain.*left, right/)
    expect(proposal.reload).to be_proposed
  end

  it "rejects multiple root and leaf child graphs under the default linear policy" do
    proposal = epic_proposal
    first = child_for(proposal, "first")
    second = child_for(proposal, "second")
    third = child_for(proposal, "third")
    fourth = child_for(proposal, "fourth")
    depend_on(second, first)
    depend_on(fourth, third)

    expect {
      described_class.new(user: user).file!(proposal)
    }.to raise_error(ArgumentError, /single chain.*first, third/)
    expect(proposal.reload).to be_proposed
  end

  it "rejects a new child Job proposal that doesn't chain onto the target Epic's existing Jobs" do
    target_epic = Factories.epic(user: user, repository: repository, title: "Existing epic")
    existing_job = Factories.job_record(user: user, repository: repository, epic: target_epic, issue_number: 9)
    proposal = epic_proposal
    proposal.update!(target_epic: target_epic)
    child_for(proposal, "orphan")

    expect {
      described_class.new(user: user).file!(proposal)
    }.to raise_error(ArgumentError, /single chain.*orphan, #{Regexp.escape(existing_job.slug)}/)
    expect(proposal.reload).to be_proposed
  end

  it "wires depends_on_job_ids onto the target Epic's existing Jobs and accepts the resulting chain" do
    target_epic = Factories.epic(user: user, repository: repository, title: "Existing epic")
    existing_job = Factories.job_record(user: user, repository: repository, epic: target_epic, issue_number: 9)
    proposal = epic_proposal
    proposal.update!(target_epic: target_epic)
    child = child_for(proposal, "next-step")
    child.update!(depends_on_job_ids: [ existing_job.id ])

    result = described_class.new(user: user).file!(proposal)

    expect(result.jobs.sole.dependencies.map(&:depends_on_job)).to contain_exactly(existing_job)
  end

  it "materializes deployment-stage requirements for child Job depends_on_job_ids" do
    stub_deployment_stage("staging")
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 7)
    proposal = epic_proposal
    child = child_for(proposal, "deploy-gated-child")
    child.update!(
      depends_on_job_ids: [ prerequisite.id ],
      dependency_requirements: [
        {
          "job_id" => prerequisite.id,
          "satisfaction_mode" => "deployment_stage",
          "required_deployment_stage_name" => "staging"
        }
      ]
    )

    result = described_class.new(user: user).file!(proposal)

    expect(result.jobs.sole.dependencies.sole).to have_attributes(
      depends_on_job: prerequisite,
      satisfaction_mode: "deployment_stage",
      required_deployment_stage_name: "staging"
    )
  end

  it "rolls back invalid deployment-stage requirements before confirming child Jobs" do
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [], source: ".syrus.yml", note: "no deployment_stages configured")
    )
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 7)
    proposal = epic_proposal
    child = child_for(proposal, "invalid-deploy-gated-child")
    child.update!(
      depends_on_job_ids: [ prerequisite.id ],
      dependency_requirements: [
        {
          "job_id" => prerequisite.id,
          "satisfaction_mode" => "deployment_stage",
          "required_deployment_stage_name" => "staging"
        }
      ]
    )

    expect {
      expect {
        described_class.new(user: user).file!(proposal)
      }.to raise_error(ArgumentError, /requires deployment_stages to be configured/)
    }.to change(JobDependency, :count).by(0).and change(Job, :count).by(0)
    expect(proposal.reload).to be_proposed
  end

  %w[landed closed].each do |mode|
    it "keeps a pending #{mode} gate through resolution and evaluates a failed upstream by mode" do
      upstream = chat_session.proposals.create!(slug: "upstream", title: "Upstream", body: "Build.", kind: "job")
      bundle = epic_proposal
      child = child_for(bundle, "consumer")
      child.update!(dependency_requirements: [ { proposal_slug: upstream.slug, satisfaction_mode: mode } ])
      depend_on(child, upstream)

      described_class.new(user: user).file!(bundle)
      gate = child.reload.job.dependencies.sole
      expect(gate).to have_attributes(unresolved_chat_proposal: upstream, satisfaction_mode: mode)
      expect(gate).not_to be_execution_dependency_satisfied

      ChatProposalFiler.new(user: user, repository: repository).file!([ upstream ])
      upstream.reload.job.update_columns(state: "implemented", branch_name: "feature", pr_number: 42)
      upstream.job.runs.first!.update!(head_sha: "b" * 40)
      expect(gate.reload).to have_attributes(depends_on_job: upstream.job, satisfaction_mode: mode)
      expect(child.job.reload).not_to be_stack_ready_for_execution
      upstream.job.update_columns(state: "closed", closure_reason: "cancelled")
      expect(gate.reload.execution_dependency_satisfied?).to eq(mode == "closed")
      expect(gate.dependency_terminal_unsuccessful_for_execution?).to eq(mode == "landed")
    end
  end

  it "creates pending Job dependencies for unresolved cross-card Job proposal references" do
    prerequisite = chat_session.proposals.create!(
      slug: "upstream-job",
      title: "Upstream",
      body: "Do this first.",
      kind: "job",
      repository: repository
    )
    proposal = epic_proposal
    child = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "child",
      title: "Child",
      body: "Build it.",
      repository: repository
    )
    ChatProposalDependency.create!(proposal: child, depends_on: prerequisite)

    result = described_class.new(user: user).file!(proposal)

    dependency = child.reload.job.dependencies.first
    expect(result.jobs.first.dependencies).to contain_exactly(dependency)
    expect(dependency).to have_attributes(
      depends_on_job_id: nil,
      unresolved_chat_proposal_id: prerequisite.id,
      source: "manual",
      created_by_user: user
    )
  end

  it "resolves pending cross-card Job proposal dependencies when the upstream proposal is confirmed" do
    prerequisite = chat_session.proposals.create!(
      slug: "upstream-job",
      title: "Upstream",
      body: "Do this first.",
      kind: "job",
      repository: repository
    )
    proposal = epic_proposal
    child = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "child",
      title: "Child",
      body: "Build it.",
      repository: repository
    )
    ChatProposalDependency.create!(proposal: child, depends_on: prerequisite)

    described_class.new(user: user).file!(proposal)
    ChatProposalFiler.new(user: user, repository: repository).file!([ prerequisite ])

    dependency = child.reload.job.dependencies.first
    expect(dependency).to be_resolved
    expect(dependency.depends_on_job).to eq(prerequisite.reload.job)
    expect(dependency.unresolved_chat_proposal_id).to be_nil
  end

  it "rejects child proposal dependencies that resolve to closed unsuccessful Jobs" do
    prerequisite = chat_session.proposals.create!(
      slug: "upstream-job",
      title: "Upstream",
      body: "Do this first.",
      kind: "job",
      repository: repository
    )
    ChatProposalFiler.new(user: user, repository: repository).file!([ prerequisite ])
    prerequisite.reload.job.update_columns(state: "closed", closure_reason: "cancelled", finished_at: Time.current)
    proposal = epic_proposal
    child = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "child",
      title: "Child",
      body: "Build it.",
      repository: repository
    )
    ChatProposalDependency.create!(proposal: child, depends_on: prerequisite)

    expect {
      expect {
        described_class.new(user: user).file!(proposal)
      }.to raise_error(
        ArgumentError,
        "Cannot depend on #{prerequisite.job.slug} because it is closed as cancelled and will not satisfy dependencies."
      )
    }.to change(JobDependency, :count).by(0).and change(Job, :count).by(0)
    expect(proposal.reload).to be_proposed
  end

  it "excludes rejected child Jobs from materialization" do
    proposal = epic_proposal
    kept = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "kept",
      title: "Kept",
      body: "Build it.",
      repository: repository
    )
    proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "rejected",
      title: "Rejected",
      body: "Do not build it.",
      repository: repository,
      state: "rejected",
      rejected_at: Time.current
    )

    result = described_class.new(user: user).file!(proposal)

    expect(result.jobs.size).to eq(1)
    expect(result.jobs.first.issue_title).to eq("Kept")
    expect(kept.reload).to be_confirmed
    expect(chat_session.proposals.find_by!(slug: "rejected")).to be_rejected
  end

  it "rejects confirming a bare Epic proposal with zero child Jobs" do
    proposal = epic_proposal

    expect {
      expect {
        described_class.new(user: user).file!(proposal)
      }.to raise_error(ArgumentError, /must include at least one child Job/)
    }.to change(Epic, :count).by(0).and change(Job, :count).by(0)

    expect(proposal.reload).to be_proposed
  end

  it "rejects confirming a zero-child proposal targeting an existing Epic that also has no Jobs" do
    target_epic = Factories.epic(user: user, repository: repository, title: "Empty epic")
    proposal = epic_proposal
    proposal.update!(target_epic: target_epic)

    expect {
      described_class.new(user: user).file!(proposal)
    }.to raise_error(ArgumentError, /must include at least one child Job/)
    expect(proposal.reload).to be_proposed
  end

  it "allows confirming a zero-child proposal targeting an existing Epic that already has Jobs" do
    target_epic = Factories.epic(user: user, repository: repository, title: "Existing epic")
    Factories.job_record(user: user, repository: repository, epic: target_epic, issue_number: 11)
    proposal = epic_proposal
    proposal.update!(target_epic: target_epic)

    expect {
      described_class.new(user: user).file!(proposal)
    }.not_to raise_error
    expect(proposal.reload).to be_confirmed
  end

  it "allows confirming a single-child Epic proposal" do
    proposal = epic_proposal
    proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "solo",
      title: "Solo",
      body: "Build it.",
      repository: repository
    )

    result = described_class.new(user: user).file!(proposal)

    expect(result.jobs.size).to eq(1)
  end

  it "rejects archived proposal repositories before creating records" do
    repository.archive!
    proposal = epic_proposal
    proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "child",
      title: "Child",
      body: "Build it.",
      repository: repository
    )

    expect {
      expect {
        described_class.new(user: user).file!(proposal)
      }.to raise_error(ArgumentError, /repository #{repository.slug} is archived/)
    }.to change(Epic, :count).by(0).and change(Job, :count).by(0)

    expect(proposal.reload).to be_proposed
  end

  it "rolls back the Epic when a child Job cannot be created" do
    other_repository = Factories.repository(user: user)
    proposal = epic_proposal
    good = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "good",
      title: "Good",
      body: "Same repo.",
      repository: repository
    )
    bad = proposal.child_proposals.create!(
      chat_session: chat_session,
      slug: "bad",
      title: "Bad",
      body: "Different repo.",
      repository: other_repository
    )
    depend_on(bad, good)

    expect {
      expect {
        described_class.new(user: user).file!(proposal)
      }.to raise_error(ActiveRecord::RecordInvalid, /Epic must belong to the same repository/)
    }.to change(Epic, :count).by(0).and change(Job, :count).by(0)

    expect(proposal.reload).to be_proposed
    expect(proposal.epic).to be_nil
  end
end
