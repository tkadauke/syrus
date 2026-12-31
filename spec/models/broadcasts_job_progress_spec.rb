require "rails_helper"

RSpec.describe BroadcastsJobProgress, :app_events do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository, state: "queued") }
  let(:chat_session) { ChatSession.create!(user: user) }

  before do
    allow(AppUserChannel).to receive(:broadcast_to)
    BroadcastsJobProgress::HIGH_CHURN_BROADCAST_DEADLINES.clear
  end

  it "broadcasts a job update when a Workflow is created" do
    workflow = Workflow.create!(job: job, trigger_kind: "initial")

    expect(AppUserChannel).to have_received(:broadcast_to).with(
      user,
      hash_including(
        "type" => "job.updated",
        "resource" => "job",
        "id" => job.id,
        "changed" => include("workflow.created", "id", "job_id", "trigger_kind"),
        "payload" => {
          "fields" => hash_including(
            "state" => "queued",
            "issue_title" => job.issue_title,
            "title_pending" => false
          )
        }
      )
    )
    expect(workflow).to be_persisted
  end

  # Silenced, a progress change has nothing to send, so it does not look up
  # the Job, the work unit's other members or the chats that track it either.
  it "sends nothing for a progress change while app events are silenced" do
    chat_session
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    step = Step.create!(workflow: workflow, kind: "implement", position: 0)
    allow(ActionCable.server).to receive(:broadcast)
    RSpec::Mocks.space.proxy_for(AppUserChannel).reset
    allow(AppUserChannel).to receive(:broadcast_to)
    AppEvents.silenced = true

    step.start!
    step.save!

    expect(AppUserChannel).not_to have_received(:broadcast_to)
    expect(ActionCable.server).not_to have_received(:broadcast)
    expect(step.reload).to be_running
  end

  it "broadcasts a job update when a Step changes progress state" do
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    step = Step.create!(workflow: workflow, kind: "implement", position: 0)
    RSpec::Mocks.space.proxy_for(AppUserChannel).reset
    allow(AppUserChannel).to receive(:broadcast_to)

    step.start!
    step.save!

    expect(AppUserChannel).to have_received(:broadcast_to).with(
      user,
      hash_including(
        "type" => "job.updated",
        "resource" => "job",
        "id" => job.id,
        "changed" => include("step.updated", "state", "started_at")
      )
    )
  end

  it "invalidates member Job workflow payloads when an externally owned Workflow advances" do
    member_job = Factories.job_record(user:, repository:)
    workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: job)
    workflow.work_unit.work_unit_members.create!(job: member_job, role: "member")
    step = workflow.steps.first
    allow(ActionCable.server).to receive(:broadcast)

    step.start!
    step.save!

    expect(ActionCable.server).to have_received(:broadcast).with(
      JobChannel.stream_name(member_job.id),
      hash_including(
        "type" => "job.updated",
        "resource" => "job",
        "id" => member_job.id,
        "changed" => include("step.updated", "state", "started_at")
      )
    )
  end

  it "invalidates member Job workflow payloads when WorkUnit progress changes" do
    member_job = Factories.job_record(user:, repository:)
    workflow = WorkUnits::Launcher.instantiate(kind: "stack_rebase", job: job)
    workflow.work_unit.work_unit_members.create!(job: member_job, role: "member")
    allow(ActionCable.server).to receive(:broadcast)

    workflow.work_unit.update!(state: "blocked", blocked_reason: "admission_control")

    expect(ActionCable.server).to have_received(:broadcast).with(
      JobChannel.stream_name(member_job.id),
      hash_including(
        "type" => "job.updated",
        "resource" => "job",
        "id" => member_job.id,
        "changed" => include("workflow.work_unit_updated", "state", "blocked_reason")
      )
    )
  end

  it "broadcasts a job update when a Run changes progress state" do
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    step = Step.create!(workflow: workflow, kind: "implement", position: 0)
    run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "running")
    RSpec::Mocks.space.proxy_for(AppUserChannel).reset
    allow(AppUserChannel).to receive(:broadcast_to)

    run.succeed!
    run.save!

    expect(AppUserChannel).to have_received(:broadcast_to).with(
      user,
      hash_including(
        "type" => "job.updated",
        "resource" => "job",
        "id" => job.id,
        "changed" => include("run.updated", "state", "finished_at")
      )
    )
  end

  it "broadcasts a landing-lanes invalidation when a grader changes state in an occupied lane" do
    collaborator = Factories.user(admin: false)
    team = Team.create!(name: "Landing operators")
    team.team_memberships.create!(user: collaborator, role: "member")
    team.team_repositories.create!(repository:, role: "admin")
    workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
    intent = WorkIntent.create!(
      kind: "auto_merge", state: "requested", repository:, scope_type: "job", scope_id: job.id,
      actor: user, source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent, workflow:, kind: "auto_merge", state: "running", repository:,
      scope_type: "job", scope_id: job.id
    )
    unit.work_unit_members.create!(job:, role: "primary")
    unit.work_unit_locks.create!(lock_key: "landing:repository:#{repository.id}")
    grader = Step.create!(workflow:, kind: "grader", position: 1, details: { "name" => "rspec", "timeout_minutes" => 10 })
    RSpec::Mocks.space.proxy_for(AppUserChannel).reset
    allow(AppUserChannel).to receive(:broadcast_to)

    grader.start!
    grader.save!

    expect(AppUserChannel).to have_received(:broadcast_to).with(
      user,
      hash_including(
        "type" => "landing_lanes.updated",
        "resource" => "landing_lanes",
        "id" => repository.id,
        "payload" => include("path" => "/api/v1/app/landing_lanes", "repository_id" => repository.id)
      )
    )
    expect(AppUserChannel).to have_received(:broadcast_to).with(
      collaborator,
      hash_including(
        "type" => "landing_lanes.updated",
        "resource" => "landing_lanes",
        "id" => repository.id
      )
    )
  end

  it "broadcasts a landing-lanes invalidation after a terminal workflow releases its lane" do
    workflow = Workflow.create!(job: job, trigger_kind: "auto_merge", state: "running")
    intent = WorkIntent.create!(
      kind: "auto_merge", state: "requested", repository:, scope_type: "job", scope_id: job.id,
      actor: user, source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent, workflow:, kind: "auto_merge", state: "running", repository:,
      scope_type: "job", scope_id: job.id
    )
    unit.work_unit_members.create!(job:, role: "primary")
    lock = unit.work_unit_locks.create!(lock_key: "landing:repository:#{repository.id}")
    RSpec::Mocks.space.proxy_for(AppUserChannel).reset
    allow(AppUserChannel).to receive(:broadcast_to)

    workflow.cancel!
    workflow.save!

    expect(unit.reload).to be_cancelled
    expect(lock.reload).not_to be_active
    expect(AppUserChannel).to have_received(:broadcast_to).with(
      user,
      hash_including(
        "type" => "landing_lanes.updated",
        "resource" => "landing_lanes",
        "id" => repository.id
      )
    )
  end

  it "does not inspect landing ownership for a non-landing workflow update" do
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    step = Step.create!(workflow:, kind: "implement", position: 0)
    queries = []
    subscriber = ->(_name, _started, _finished, _id, event) do
      queries << event[:sql] unless event[:name] == "SCHEMA" || event[:cached]
    end

    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      step.start!
      step.save!
    end

    expect(queries.grep(/work_unit_locks/i)).to be_empty
  end

  it "does not broadcast for heartbeat-only Run updates" do
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    step = Step.create!(workflow: workflow, kind: "implement", position: 0)
    run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "running")
    RSpec::Mocks.space.proxy_for(AppUserChannel).reset
    allow(AppUserChannel).to receive(:broadcast_to)

    run.update!(last_heartbeat_at: Time.current)

    expect(AppUserChannel).not_to have_received(:broadcast_to)
  end

  it "debounces high-churn Run telemetry updates without delaying state changes" do
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    step = Step.create!(workflow: workflow, kind: "implement", position: 0)
    run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "running")
    RSpec::Mocks.space.proxy_for(AppUserChannel).reset
    allow(AppUserChannel).to receive(:broadcast_to)

    run.update!(agent_turns: 1)
    run.update!(input_tokens: 100)

    expect(AppUserChannel).to have_received(:broadcast_to).with(
      user,
      hash_including(
        "type" => "job.updated",
        "resource" => "job",
        "id" => job.id,
        "changed" => include("run.updated", "agent_turns")
      )
    ).once

    run.succeed!
    run.save!

    expect(AppUserChannel).to have_received(:broadcast_to).with(
      user,
      hash_including(
        "type" => "job.updated",
        "resource" => "job",
        "id" => job.id,
        "changed" => include("run.updated", "state", "finished_at")
      )
    )
  end

  it "broadcasts the resource-specific field patch on the job-scoped channel, not the user channel" do
    allow(ActionCable.server).to receive(:broadcast)

    workflow = Workflow.create!(job: job, trigger_kind: "initial")

    expect(ActionCable.server).to have_received(:broadcast).with(
      JobChannel.stream_name(job.id),
      hash_including(
        "type" => "workflow.created",
        "resource" => "workflow",
        "id" => workflow.id,
        "payload" => hash_including("fields")
      )
    )
    expect(AppUserChannel).not_to have_received(:broadcast_to).with(user, hash_including("resource" => "workflow"))
  end

  describe "chat session broadcasts" do
    it "broadcasts a chat.updated event to confirmed chat sessions linked to the job" do
      ChatProposal.create!(
        chat_session: chat_session,
        job: job,
        kind: "job",
        state: "confirmed",
        slug: "linked-proposal",
        title: "Linked proposal",
        body: "Do the thing."
      )

      Workflow.create!(job: job, trigger_kind: "initial")

      expect(AppUserChannel).to have_received(:broadcast_to).with(
        user,
        hash_including(
          "type" => "chat.updated",
          "resource" => "chat",
          "id" => chat_session.id,
          "payload" => hash_including("action" => "job_status_changed", "job_id" => job.id, "item" => hash_including("job_id" => job.id))
        )
      )
    end

    it "does not broadcast a chat.updated event when no confirmed proposals link the job" do
      ChatProposal.create!(
        chat_session: chat_session,
        job: job,
        kind: "job",
        state: "proposed",
        slug: "unconfirmed-proposal",
        title: "Unconfirmed proposal",
        body: "Not yet confirmed."
      )

      Workflow.create!(job: job, trigger_kind: "initial")

      expect(AppUserChannel).not_to have_received(:broadcast_to).with(
        user,
        hash_including("type" => "chat.updated")
      )
    end

    it "broadcasts a chat.updated event when a direct job is linked to the chat session" do
      job.update!(kind: "direct", issue_number: nil, linked_chat_id: chat_session.id)

      Workflow.create!(job: job, trigger_kind: "chat_feedback")

      expect(AppUserChannel).to have_received(:broadcast_to).with(
        user,
        hash_including(
          "type" => "chat.updated",
          "resource" => "chat",
          "id" => chat_session.id,
          "payload" => hash_including("action" => "job_status_changed", "job_id" => job.id, "item" => hash_including("job_id" => job.id))
        )
      )
    end

    # Regression: the chat status query raised (MySQL "Out of sort memory")
    # from this after-commit broadcast, and the exception escaped into the
    # Run whose state change had already committed -- production graders
    # failed on a UI hint.
    it "does not fail the change it describes when the chat status query raises" do
      job.update!(kind: "direct", issue_number: nil, linked_chat_id: chat_session.id)
      # The broadcast reads only the Job items, through `.items`.
      allow(ChatJobStatusQuery).to receive(:items)
        .and_raise(ActiveRecord::StatementInvalid, "Mysql2::Error: Out of sort memory")

      workflow = nil
      expect { workflow = Workflow.create!(job: job, trigger_kind: "chat_feedback") }.not_to raise_error

      expect(workflow).to be_persisted
      expect(AppUserChannel).not_to have_received(:broadcast_to).with(
        user,
        hash_including("type" => "chat.updated")
      )
    end

    it "broadcasts to each distinct chat session exactly once when multiple proposals link the same session" do
      2.times do |i|
        ChatProposal.create!(
          chat_session: chat_session,
          job: job,
          kind: "job",
          state: "confirmed",
          slug: "proposal-#{i}",
          title: "Proposal #{i}",
          body: "The #{i}th proposal."
        )
      end

      Workflow.create!(job: job, trigger_kind: "initial")

      expect(AppUserChannel).to have_received(:broadcast_to).with(
        user,
        hash_including("type" => "chat.updated", "id" => chat_session.id)
      ).once
    end
  end
end
