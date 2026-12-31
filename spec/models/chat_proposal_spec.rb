require "rails_helper"

RSpec.describe ChatProposal do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  describe "goal provenance" do
    it "does not silently stamp proposals created while a goal is active" do
      ChatGoal.create!(
        chat_session: chat_session,
        user: user,
        repository: repository,
        prompt: "Ship goal mode"
      )

      proposal = chat_session.proposals.create!(
        slug: "ordinary-proposal",
        title: "Ordinary proposal",
        body: "Do the thing.",
        kind: "job"
      )

      expect(proposal.chat_goal).to be_nil
      expect(proposal.goal_prompt_snapshot).to be_nil
    end

    it "stamps explicitly goal-linked proposals with an immutable prompt snapshot" do
      goal = ChatGoal.create!(
        chat_session: chat_session,
        user: user,
        repository: repository,
        prompt: "Ship goal mode",
        completion_condition: "All goal work is visible",
        approval_policy: "manual",
        auto_file_proposals: true
      )

      proposal = chat_session.proposals.create!(
        slug: "goal-proposal",
        title: "Goal proposal",
        body: "Do the thing.",
        kind: "job",
        chat_goal: goal
      )
      goal.update!(prompt: "Edited later")
      proposal.update!(state: "rejected", rejected_at: Time.current)

      expect(proposal.reload.chat_goal).to eq(goal)
      expect(proposal.goal_prompt_snapshot).to include(
        "prompt" => "Ship goal mode",
        "completion_condition" => "All goal work is visible",
        "approval_policy" => "manual",
        "auto_file_proposals" => true,
        "auto_submit_jobs" => false
      )
      expect(proposal.goal_prompt_snapshot.dig("mode_snapshot", "mode")).to eq("planning")
      expect(proposal.goal_prompt_snapshot.fetch("prompt")).to eq("Ship goal mode")
    end

    it "does not stamp proposals when no goal is active" do
      proposal = chat_session.proposals.create!(
        slug: "ordinary-proposal",
        title: "Ordinary proposal",
        body: "Do the thing.",
        kind: "job"
      )

      expect(proposal.chat_goal).to be_nil
      expect(proposal.goal_prompt_snapshot).to be_nil
    end
  end

  include ActiveJob::TestHelper

  def proposal(slug)
    described_class.create!(
      chat_session: chat_session,
      slug: slug,
      title: "Proposal #{slug}",
      body: "Do #{slug}."
    )
  end

  describe "media_ids" do
    it "defaults to an empty array" do
      proposal = described_class.new(chat_session: chat_session)
      expect(proposal.media_ids).to eq([])
    end

    it "rejects entries that do not match the expected format" do
      proposal = described_class.new(
        chat_session: chat_session,
        slug: "media-bad",
        title: "Bad media",
        body: "x",
        media_ids: ["bogus", "snapshot:", "photo:1", "snapshot:abc"]
      )

      proposal.media_ids.each do |ref|
        proposal.media_ids = [ ref ]
        expect(ChatMediaRef.valid?(ref)).to be(false)
        expect(proposal).not_to be_valid
        expect(proposal.errors[:media_ids]).to be_present
      end
    end

    it "accepts valid format entries when IDs belong to the session" do
      snapshot = Whiteboard::Snapshot.create!(
        chat_session: chat_session,
        name: "Test",
        scene_json: { "elements" => [], "appState" => {} },
        snapshot_kind: "manual",
        element_count: 0
      )

      proposal = described_class.new(
        chat_session: chat_session,
        slug: "media-ok",
        title: "OK media",
        body: "x",
        media_ids: ["snapshot:#{snapshot.id}"]
      )

      expect(proposal).to be_valid
    end

    it "rejects a snapshot ID that belongs to a different chat session" do
      other_session = ChatSession.create!(user: user, repository: repository)
      snapshot = Whiteboard::Snapshot.create!(
        chat_session: other_session,
        name: "Other snapshot",
        scene_json: { "elements" => [], "appState" => {} },
        snapshot_kind: "manual",
        element_count: 0
      )

      proposal = described_class.new(
        chat_session: chat_session,
        slug: "media-cross",
        title: "Cross-session snapshot",
        body: "x",
        media_ids: ["snapshot:#{snapshot.id}"]
      )

      expect(ChatMediaRef.valid?(proposal.media_ids.sole)).to be(true)
      expect(proposal).not_to be_valid
      expect(proposal.errors[:media_ids]).to be_present
    end

    it "rejects a chat_image ID that is not attached to the session" do
      proposal = described_class.new(
        chat_session: chat_session,
        slug: "media-cross-image",
        title: "Cross-session image",
        body: "x",
        media_ids: ["chat_image:99999"]
      )

      expect(ChatMediaRef.valid?(proposal.media_ids.sole)).to be(true)
      expect(proposal).not_to be_valid
      expect(proposal.errors[:media_ids]).to be_present
    end

    it "accepts a preview_panel_version ID that belongs to the session" do
      panel = PreviewPanel.create!(chat_session: chat_session, title: "Widget preview")
      version = panel.create_version!("index.html" => "<h1>hi</h1>")

      proposal = described_class.new(
        chat_session: chat_session,
        slug: "media-preview-panel",
        title: "Preview panel media",
        body: "x",
        media_ids: ["preview_panel_version:#{version.id}"]
      )

      expect(proposal).to be_valid
    end

    it "rejects a preview_panel_version ID that belongs to a different chat session" do
      other_session = ChatSession.create!(user: user, repository: repository)
      panel = PreviewPanel.create!(chat_session: other_session, title: "Widget preview")
      version = panel.create_version!("index.html" => "<h1>hi</h1>")

      proposal = described_class.new(
        chat_session: chat_session,
        slug: "media-cross-preview-panel",
        title: "Cross-session preview panel",
        body: "x",
        media_ids: ["preview_panel_version:#{version.id}"]
      )

      expect(ChatMediaRef.valid?(proposal.media_ids.sole)).to be(true)
      expect(proposal).not_to be_valid
      expect(proposal.errors[:media_ids]).to be_present
    end
  end

  it "creates a proposed syrus issue proposal by default" do
    proposal = described_class.create!(
      chat_session: chat_session,
      slug: "roman-footer",
      title: "Roman footer",
      body: "Add a constitutionally proportionate Latin footer."
    )

    expect(proposal).to be_proposed
    expect(proposal).to be_syrus_issue
    expect(proposal.route_to_backlog).to be(false)
    expect(proposal.initial_job_state_for(user)).to eq("triaging")
  end

  it "routes direct Job proposals to backlog when explicitly requested" do
    proposal = described_class.create!(
      chat_session: chat_session,
      slug: "hold-direct-job",
      title: "Hold direct Job",
      body: "Queue later.",
      kind: "job",
      route_to_backlog: true
    )

    expect(proposal).to be_direct_job_proposal
    expect(proposal.initial_job_state_for(user)).to eq("backlog")
  end

  it "validates required fields and enum values" do
    proposal = described_class.new(chat_session: chat_session, kind: "bogus", state: "lost")

    expect(proposal).not_to be_valid
    expect(proposal.errors.where(:slug, :blank)).to be_present
    expect(proposal.errors.where(:title, :blank)).to be_present
    expect(proposal.errors.where(:body, :blank)).to be_present
    expect(proposal.errors[:kind]).to be_present
    expect(proposal.errors[:state]).to be_present
  end

  it "requires slugs to be unique within a chat session" do
    proposal("same")
    duplicate = described_class.new(
      chat_session: chat_session,
      slug: "same",
      title: "Duplicate",
      body: "This should not fit in the same session."
    )

    expect(duplicate).not_to be_valid
    expect(duplicate.errors.where(:slug, :taken)).to be_present
  end

  it "allows the same slug in different chat sessions" do
    proposal("same")
    other_session = ChatSession.create!(user: user, repository: repository)

    duplicate_elsewhere = described_class.new(
      chat_session: other_session,
      slug: "same",
      title: "Duplicate elsewhere",
      body: "This is a different session."
    )

    expect(duplicate_elsewhere).to be_valid
  end

  describe ".topological_sort" do
    it "returns proposals in dependency order with roots first" do
      root = proposal("root")
      middle = proposal("middle")
      leaf = proposal("leaf")
      independent = proposal("independent")

      ChatProposalDependency.create!(proposal: middle, depends_on: root)
      ChatProposalDependency.create!(proposal: leaf, depends_on: middle)

      sorted = described_class.topological_sort(described_class.where(id: [ leaf.id, independent.id, middle.id, root.id ]))

      expect(sorted.index(root)).to be < sorted.index(middle)
      expect(sorted.index(middle)).to be < sorted.index(leaf)
      expect(sorted).to contain_exactly(root, middle, leaf, independent)
    end

    it "raises when the scoped proposals contain a cycle" do
      a = proposal("a")
      b = proposal("b")

      ChatProposalDependency.insert_all!([
        { proposal_id: a.id, depends_on_id: b.id, created_at: Time.current, updated_at: Time.current },
        { proposal_id: b.id, depends_on_id: a.id, created_at: Time.current, updated_at: Time.current }
      ])

      expect { described_class.topological_sort(described_class.where(id: [ a.id, b.id ])) }
        .to raise_error(ArgumentError)
    end
  end

  describe ".transitive_upstream_closure" do
    it "returns originals and all transitive dependencies" do
      root = proposal("root")
      middle = proposal("middle")
      leaf = proposal("leaf")
      unrelated = proposal("unrelated")

      ChatProposalDependency.create!(proposal: middle, depends_on: root)
      ChatProposalDependency.create!(proposal: leaf, depends_on: middle)

      expect(described_class.transitive_upstream_closure([ leaf ])).to contain_exactly(root, middle, leaf)
      expect(described_class.transitive_upstream_closure([ unrelated ])).to contain_exactly(unrelated)
    end
  end

  describe ".transitive_downstream_closure" do
    it "returns originals and all transitive dependents" do
      root = proposal("root")
      middle = proposal("middle")
      leaf = proposal("leaf")
      unrelated = proposal("unrelated")

      ChatProposalDependency.create!(proposal: middle, depends_on: root)
      ChatProposalDependency.create!(proposal: leaf, depends_on: middle)

      expect(described_class.transitive_downstream_closure([ root ])).to contain_exactly(root, middle, leaf)
      expect(described_class.transitive_downstream_closure([ unrelated ])).to contain_exactly(unrelated)
    end
  end

  describe "unresolved JobDependency placeholders" do
    it "keeps queued workflows blocked when a proposal is rejected" do
      blocked_job = Factories.job_record(user: user, repository: repository, kind: "direct", issue_number: nil, state: "queued")
      _workflow, first_step = queued_workflow_for(blocked_job)
      dependency = JobDependency.create!(
        job: blocked_job,
        unresolved_chat_proposal: proposal("discarded-upstream"),
        source: "manual",
        created_by_user: user
      )

      expect {
        dependency.unresolved_chat_proposal.update!(state: "rejected")
      }.not_to change { first_step.runs.count }
      expect(dependency.reload.pending_reference_state).to eq("orphaned")
    end

    it "prevents permanent deletion while a Job depends on the proposal" do
      blocked_job = Factories.job_record(user: user, repository: repository, kind: "direct", issue_number: nil, state: "queued")
      _workflow, first_step = queued_workflow_for(blocked_job)
      upstream = proposal("deleted-upstream")
      dependency = JobDependency.create!(
        job: blocked_job,
        unresolved_chat_proposal: upstream,
        source: "manual",
        created_by_user: user
      )

      expect {
        expect { upstream.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
      }.not_to change { first_step.runs.count }
      expect(dependency.reload.unresolved_chat_proposal).to eq(upstream)
    end
  end

  def queued_workflow_for(job)
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "queued")
    attach_work_unit(workflow, state: "queued")
    first_step = Step.create!(workflow: workflow, kind: "implement", position: 0)
    [ workflow, first_step ]
  end
end
