require "rails_helper"

RSpec.describe Mcp::Tools::SubmitChatFeedbackTool do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server(current_message: nil)
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: chat_session, current_message: current_message }.compact
    )
  end

  def call_tool(arguments = nil, current_message: nil, **keyword_arguments)
    arguments = (arguments || {}).merge(keyword_arguments)
    raw = server(current_message: current_message).handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "submit_chat_feedback", arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  it "creates a pending confirmation for an implemented job without queueing immediately" do
    job = Factories.job_record(repository: repository, state: "implemented")

    expect {
      @response = call_tool(job_id: job.id, feedback: "Please tighten the retry explanation.")
    }.not_to have_enqueued_job(RunJob)

    body = payload(@response)
    pending_action = chat_session.pending_actions.find(body[:pending_action_id])

    expect(@response.dig(:result, :isError)).to be_falsey
    expect(body).to include(state: "pending")
    expect(body[:message]).to eq("Chat feedback requires operator confirmation.")
    expect(pending_action).to be_pending
    expect(pending_action).to have_attributes(action: "submit_chat_feedback", requested_by: "agent")
    expect(pending_action.payload).to eq("job_id" => job.id, "feedback" => "Please tighten the retry explanation.", "media" => [])
    expect(job.workflows.where(trigger_kind: "chat_feedback")).to be_empty
  end

  it "anchors feedback confirmations to the supplied current user message" do
    previous_assistant_message = chat_session.messages.create!(role: "assistant", content: { "text" => "Previous turn." })
    user_message = chat_session.messages.create!(role: "user", content: { "text" => "Please submit feedback." })
    job = Factories.job_record(repository: repository, state: "implemented")

    response = call_tool(
      { job_id: job.id, feedback: "Please tighten the retry explanation." },
      current_message: user_message
    )
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect(pending_action.message).to eq(user_message)
    expect(previous_assistant_message.reload.pending_action).to be_nil
  end

  it "queues a chat_feedback workflow only after confirmation" do
    job = Factories.job_record(repository: repository, state: "implemented")
    response = call_tool(job_id: job.id, feedback: "Please tighten the retry explanation.")
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect {
      pending_action.confirm!(user: user)
    }.to have_enqueued_job(RunJob)

    workflow = pending_action.reload.result

    expect(pending_action).to be_confirmed
    expect(workflow).to have_attributes(trigger_kind: "chat_feedback", agent_provider: job.agent_provider)
    expect(workflow.artifact("chat_feedback")).to eq("Please tighten the retry explanation.")
    expect(workflow.steps.map(&:kind)).to include("respond", "summarize_amend", "push")
  end

  it "queues confirmed feedback behind an unrelated active workflow" do
    job = Factories.job_record(repository: repository, state: "implemented")
    visual_diff = WorkUnits::Launcher.instantiate(kind: "visual_diff", job: job)
    visual_diff.start!

    response = call_tool(job_id: job.id, feedback: "Please tighten the retry explanation.")
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect {
      pending_action.confirm!(user: user)
    }.not_to have_enqueued_job(RunJob)

    workflow = pending_action.reload.result
    work_unit = workflow.work_unit

    expect(pending_action).to be_confirmed
    expect(workflow).to have_attributes(trigger_kind: "chat_feedback", state: "queued")
    expect(workflow.artifact("chat_feedback")).to eq("Please tighten the retry explanation.")
    expect(work_unit).to have_attributes(kind: "chat_feedback", state: "blocked", blocked_reason: "active_work_lock")
    expect(work_unit.blocked_details).to include(
      "lock_key" => "job:#{job.id}",
      "workflow_id" => visual_diff.id
    )

    visual_diff.succeed!

    expect {
      WorkUnits::Launcher.start!(workflow)
    }.to have_enqueued_job(RunJob)
    expect(work_unit.reload).to be_queued
    expect(work_unit.blocked_reason).to be_nil
  end

  it "lets the operator reject the pending feedback without queueing work" do
    job = Factories.job_record(repository: repository, state: "implemented")
    response = call_tool(job_id: job.id, feedback: "Please tighten the retry explanation.")
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect {
      pending_action.reject!
    }.not_to have_enqueued_job(RunJob)

    expect(pending_action.reload).to be_rejected
    expect(job.workflows.where(trigger_kind: "chat_feedback")).to be_empty
  end

  it "creates a queued pending action for a running job" do
    job = Factories.job_record(repository: repository, state: "running")

    response = call_tool(job_id: job.id, feedback: "Please tighten the retry explanation.")
    body = payload(response)
    pending_action = chat_session.pending_actions.find(body[:pending_action_id])

    expect(response.dig(:result, :isError)).to be_falsey
    expect(body).to include(status: "queued", state: "queued")
    expect(body[:message]).to include("Feedback queued")
    expect(pending_action).to be_queued
    expect(pending_action).to have_attributes(action: "submit_chat_feedback", requested_by: "agent")
    expect(pending_action.payload).to eq("job_id" => job.id, "feedback" => "Please tighten the retry explanation.", "media" => [])
    expect(job.workflows.where(trigger_kind: "chat_feedback")).to be_empty
  end

  it "promotes queued feedback when the running job becomes implemented" do
    job = Factories.job_record(repository: repository, state: "running")
    response = call_tool(job_id: job.id, feedback: "Please tighten the retry explanation.")
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    allow(AppEvents).to receive(:broadcast)

    job.mark_implemented!
    # Transactional specs do not commit the Job update, so exercise the
    # after_update_commit hook body directly after verifying the state change.
    expect(job).to be_implemented
    ChatPendingAction.promote_queued_for_job!(job)

    expect(pending_action.reload).to be_pending
    expect(AppEvents).to have_received(:broadcast).with(
      hash_including(
        user: user,
        resource: "chat",
        id: chat_session.id,
        changed: [ "pending_action_updated" ],
        payload: hash_including(action: "pending_action_updated", pending_action_id: pending_action.id, state: "pending")
      )
    )
  end

  describe "on a Job whose implementation is blocked" do
    let(:blocked_job) do
      job = Factories.job(user: user, repository: repository)
      workflow = job.workflows.first
      workflow.update_columns(state: "blocked", finished_at: Time.current)
      workflow.set_artifact!("cannot_proceed", { "reason" => "Compose and Kubernetes are unavailable on this worker" })
      job.update_columns(state: "running")
      job.reload
    end

    it "asks for confirmation right away instead of queueing behind a run that will never finish" do
      response = call_tool(job_id: blocked_job.id, feedback: "Drop the cluster drills from the acceptance criteria.")
      pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

      expect(response.dig(:result, :isError)).to be_falsey
      expect(pending_action).to be_pending
    end

    it "retries the implementation with the feedback as operator context once confirmed" do
      blocked_workflow = blocked_job.workflows.first
      response = call_tool(job_id: blocked_job.id, feedback: "Drop the cluster drills from the acceptance criteria.")
      pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

      pending_action.confirm!(user: user)

      retry_workflow = pending_action.reload.result
      expect(pending_action).to be_confirmed
      expect(retry_workflow).to have_attributes(trigger_kind: "retry")
      expect(retry_workflow.artifact("implementation_retry")).to be(true)
      expect(retry_workflow.artifact("replay_context")).to include("Drop the cluster drills from the acceptance criteria.")
      expect(blocked_workflow.reload).to be_cancelled
      expect(blocked_job.workflows.where(trigger_kind: "chat_feedback")).to be_empty
    end

    it "retires a blocked feedback workflow and runs the new feedback on the existing branch" do
      job = Factories.job(user: user, repository: repository)
      job.workflows.first.update_columns(state: "succeeded", finished_at: 1.hour.ago)
      job.update_columns(state: "implemented", pr_number: 77, branch_name: "syrus/issue-77")
      ChatFeedbackSubmission.call(job: job.reload, feedback: "Retitle the PR.", allowed_states: [ job.state ])
      blocked = job.workflows.where(trigger_kind: "chat_feedback").sole
      blocked.update_columns(state: "blocked", finished_at: Time.current)
      blocked.set_artifact!("cannot_proceed", { "reason" => "cannot edit the PR title" })
      job.update_columns(state: "running")
      response = call_tool(job_id: job.id, feedback: "Narrow the PR title to the progress rendering fix.")
      pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

      pending_action.confirm!(user: user)

      new_workflow = pending_action.reload.result
      expect(pending_action).to be_confirmed
      expect(new_workflow).to have_attributes(trigger_kind: "chat_feedback")
      expect(new_workflow.artifact("chat_feedback")).to eq("Narrow the PR title to the progress rendering fix.")
      expect(blocked.reload).to be_cancelled
      # The implemented branch is kept: no fresh implementation attempt.
      expect(job.workflows.where(trigger_kind: "retry")).to be_empty
    end

    # Regression (formal/SyrusModel/BlockedFeedback.lean): the same holds for
    # every blocked Workflow that works on the implemented branch, not only
    # feedback kinds. A blocked CI repair got an implementation retry from the
    # base, abandoning the PR it was repairing.
    it "keeps the implemented branch when the blocked workflow is a CI repair" do
      job = Factories.job(user: user, repository: repository)
      job.workflows.first.update_columns(state: "succeeded", finished_at: 1.hour.ago)
      job.update_columns(state: "implemented", pr_number: 77, branch_name: "syrus/issue-77")
      blocked = Workflow.create!(job: job, user: user, trigger_kind: "ci_failure", state: "blocked", finished_at: Time.current)
      blocked.set_artifact!("cannot_proceed", { "reason" => "the failing check needs a secret this workflow lacks" })
      job.update_columns(state: "running")
      response = call_tool(job_id: job.id, feedback: "Skip that check; it is being retired.")
      pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

      pending_action.confirm!(user: user)

      expect(pending_action.reload).to be_confirmed
      expect(pending_action.result).to have_attributes(trigger_kind: "chat_feedback")
      expect(blocked.reload).to be_cancelled
      expect(job.workflows.where(trigger_kind: "retry")).to be_empty
    end

    it "offers feedback queued earlier as soon as the implementation blocks" do
      job = Factories.job_record(repository: repository, state: "running")
      pending_action = chat_session.pending_actions.find(
        payload(call_tool(job_id: job.id, feedback: "Narrow the scope."))[:pending_action_id]
      )
      expect(pending_action).to be_queued
      workflow = Workflows::Initial.instantiate(job: job)
      workflow.update_columns(state: "blocked")

      Workflows::LifecyclePropagation.new(workflow).blocked!

      expect(pending_action.reload).to be_pending
    end
  end

  it "accepts jobs outside the chat repository when they belong to the chat user" do
    other_job = Factories.job_record(repository: Factories.repository(user: user), state: "implemented")

    response = call_tool(job_id: other_job.id, feedback: "Adjust this.")
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

    expect(response.dig(:result, :isError)).to be_falsey
    expect(pending_action).to have_attributes(action: "submit_chat_feedback", payload: { "job_id" => other_job.id, "feedback" => "Adjust this.", "media" => [] })
  end

  it "rejects jobs in a non-actionable state" do
    job = Factories.job_record(repository: repository, state: "triaging")

    response = call_tool(job_id: job.id, feedback: "Adjust this.")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("triaging jobs are not actionable")
    expect(job.workflows.where(trigger_kind: "chat_feedback")).to be_empty
  end

  it "stores confirmed feedback on a failed job for its next recovery" do
    job = Factories.job_record(repository: repository, state: "failed")

    response = call_tool(job_id: job.id, feedback: "Preserve the operator's requested fallback.")
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    pending_action.confirm!(user: user)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(job.job_chat_feedbacks.pending.sole).to have_attributes(
      feedback: "Preserve the operator's requested fallback.",
      workflow_id: nil
    )
    expect(job.workflows.where(trigger_kind: "chat_feedback")).to be_empty
  end

  it "rejects duplicate active chat_feedback workflows" do
    job = Factories.job_record(repository: repository, state: "implemented")
    attach_work_unit(Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "running"))

    response = call_tool(job_id: job.id, feedback: "Adjust this.")

    expect(response.dig(:result, :isError)).to be(true)
    expect(response.dig(:result, :content, 0, :text)).to include("chat_feedback workflow is already queued or running")
    expect(job.workflows.where(trigger_kind: "chat_feedback").count).to eq(1)
  end

  it "unapproves an approved job after confirmed feedback queues work" do
    job = Factories.job_record(repository: repository, state: "approved", approved_at: Time.current)

    response = call_tool(job_id: job.id, feedback: "Adjust this before landing.")
    pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])
    pending_action.confirm!(user: user)

    expect(job.reload).to be_implemented
    expect(job.approved_at).to be_nil
  end

  it "allows an admin to submit feedback on another user's job" do
    admin = Factories.user(admin: true)
    other_job = Factories.job_record(repository: Factories.repository(user: Factories.user), state: "implemented")
    admin_session = ChatSession.create!(user: admin)
    admin_server = MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: admin_session }
    )

    raw = admin_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "submit_chat_feedback", arguments: { job_id: other_job.id, feedback: "Fix this." } } }.to_json)
    response = JSON.parse(raw, symbolize_names: true)

    expect(response.dig(:result, :isError)).to be_falsey
    pending_action = admin_session.pending_actions.find(payload(response)[:pending_action_id])
    expect(pending_action).to have_attributes(action: "submit_chat_feedback", payload: { "job_id" => other_job.id, "feedback" => "Fix this.", "media" => [] })
  end

  describe "media" do
    def whiteboard_snapshot
      Whiteboard::Snapshot.create!(
        chat_session: chat_session,
        name: "My snapshot",
        scene_json: { "elements" => [ { "id" => "abc" } ], "appState" => {} },
        snapshot_kind: "manual",
        element_count: 1
      )
    end

    it "accepts a snapshot:ID media ref and threads it through the pending action payload" do
      job = Factories.job_record(repository: repository, state: "implemented")
      snapshot = whiteboard_snapshot

      response = call_tool(job_id: job.id, feedback: "See the attached whiteboard.", media: [ "snapshot:#{snapshot.id}" ])
      pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

      expect(response.dig(:result, :isError)).to be_falsey
      expect(pending_action.payload).to eq(
        "job_id" => job.id,
        "feedback" => "See the attached whiteboard.",
        "media" => [ "snapshot:#{snapshot.id}" ]
      )
    end

    it "attaches the referenced media to the Job once the pending action is confirmed" do
      job = Factories.job_record(repository: repository, state: "implemented")
      snapshot = whiteboard_snapshot
      response = call_tool(job_id: job.id, feedback: "See the attached whiteboard.", media: [ "snapshot:#{snapshot.id}" ])
      pending_action = chat_session.pending_actions.find(payload(response)[:pending_action_id])

      pending_action.confirm!(user: user)

      expect(job.job_attachments.count).to eq(1)
      expect(job.job_attachments.first).to have_attributes(kind: "pending_snapshot", source_url: "snapshot:#{snapshot.id}")
    end

    it "rejects a media ref with an invalid format" do
      job = Factories.job_record(repository: repository, state: "implemented")

      response = call_tool(job_id: job.id, feedback: "Adjust this.", media: [ "bogus-ref" ])

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("media contains invalid entry 'bogus-ref'")
    end

    it "rejects a media ref that does not belong to this chat session" do
      job = Factories.job_record(repository: repository, state: "implemented")
      other_session = ChatSession.create!(user: Factories.user)
      foreign_snapshot = Whiteboard::Snapshot.create!(
        chat_session: other_session,
        name: "Not mine",
        scene_json: { "elements" => [], "appState" => {} },
        snapshot_kind: "manual",
        element_count: 0
      )

      response = call_tool(job_id: job.id, feedback: "Adjust this.", media: [ "snapshot:#{foreign_snapshot.id}" ])

      expect(response.dig(:result, :isError)).to be(true)
      expect(response.dig(:result, :content, 0, :text)).to include("does not belong to this chat session")
    end
  end
end
