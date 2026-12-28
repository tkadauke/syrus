require "rails_helper"

RSpec.describe "Mcp::Tools side-effect pending tools" do
  include ActiveJob::TestHelper

  let!(:_bootstrap_admin) { Factories.user(admin: true) }

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [
        Mcp::Tools::ReopenJobTool,
        ScheduledTasks::McpTools::FireScheduledTaskNowTool,
        Mcp::Tools::CreateRepoDocumentTool,
        Mcp::Tools::DeleteRepoDocumentTool,
        Mcp::Tools::PollJobFeedbackTool,
        Mcp::Tools::CheckJobMergeabilityTool,
        Mcp::Tools::DelegateIssueTool,
        Mcp::Tools::PauseLandingQueueTool,
        Mcp::Tools::ResumeLandingQueueTool
      ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(name, arguments = {})
    raw = server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: name, arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true)
  end

  def text(response)
    response.dig(:result, :content, 0, :text)
  end

  def scheduled_task(attrs = {})
    ScheduledTasks::Task.create!({ repository: repository,
      user: user,
      kind: "cron",
      name: "Daily review",
      prompt: "Review the repository.",
      cron_expression: "0 9 * * *",
      pr_pileup_policy: "skip"
    }.merge(attrs))
  end

  def pending_action_from(response)
    chat_session.pending_actions.find(payload(response).fetch(:pending_action_id))
  end

  it "creates and confirms a reopen_job action" do
    job = Factories.job_record(repository: repository, state: "closed", closure_reason: "cancelled", finished_at: 1.hour.ago)

    action = pending_action_from(call_tool("reopen_job", job_id: job.id))

    expect(action).to have_attributes(action: "reopen_job", payload: { "job_id" => job.id })
    expect(action.confirm!).to be true
    expect(job.reload).to be_triaging
  end

  it "refuses reopen_job before creating a card when the Job is not closed" do
    job = Factories.job_record(repository: repository, state: "running")

    response = call_tool("reopen_job", job_id: job.id)

    expect(response.dig(:result, :isError)).to be true
    expect(text(response)).to include("Only a closed Job can be reopened")
    expect(chat_session.pending_actions.where(action: "reopen_job")).to be_empty
  end

  it "cancels reopen_job as moot when the Job is no longer closed at confirmation" do
    job = Factories.job_record(repository: repository, state: "closed", closure_reason: "cancelled", finished_at: 1.hour.ago)
    action = pending_action_from(call_tool("reopen_job", job_id: job.id))
    job.update_columns(state: "triaging", closure_reason: nil, finished_at: nil)

    expect { action.confirm! }.to raise_error(PendingActions::PreconditionMoot)
    expect(action.reload).to have_attributes(
      state: "cancelled", execution_status: "moot", execution_error_code: "not_closed"
    )
  end

  it "creates a grouped pending action for reopen_job job_ids" do
    job_one = Factories.job_record(repository: repository, state: "closed", closure_reason: "cancelled", finished_at: 1.hour.ago)
    job_two = Factories.job_record(repository: repository, issue_number: 43, state: "closed", closure_reason: "cancelled", finished_at: 1.hour.ago)

    response = call_tool("reopen_job", job_ids: [ job_one.id, job_two.id ])
    body = payload(response)
    group = PendingActionGroup.find(body.fetch(:pending_action_group_id))

    expect(body).to include(state: "pending", member_count: 2, message: "Reopen 2 Jobs?")
    expect(group.chat_pending_actions.count).to eq(2)
    expect(group.chat_pending_actions.map { |a| a.payload["job_id"] }).to contain_exactly(job_one.id, job_two.id)
    expect(group.chat_pending_actions.pluck(:action).uniq).to eq([ "reopen_job" ])

    result = group.confirm_all!(user: user)

    expect(result).to be_all_succeeded
    expect(job_one.reload).to be_triaging
    expect(job_two.reload).to be_triaging
  end

  it "rejects reopen_job when both job_id and job_ids are given" do
    job = Factories.job_record(repository: repository, state: "closed")

    response = call_tool("reopen_job", job_id: job.id, job_ids: [ job.id ])

    expect(response.dig(:result, :isError)).to be true
    expect(text(response)).to include("provide only one of job_id or job_ids")
  end

  it "rejects reopen_job with an empty job_ids array" do
    response = call_tool("reopen_job", job_ids: [])

    expect(response.dig(:result, :isError)).to be true
    expect(text(response)).to include("job_ids must not be empty")
  end

  it "creates and confirms a fire_scheduled_task_now action" do
    task = scheduled_task
    result = ScheduledTasks::Fire::Result.new(job: Factories.job_record(user: user, repository: repository, kind: "cron", scheduled_task_id: task.id, issue_number: nil), skipped: false, reason: nil)
    service = instance_double(ScheduledTasks::Fire, call: result)
    allow(ScheduledTasks::Fire).to receive(:new).with(task).and_return(service)

    action = pending_action_from(call_tool("fire_scheduled_task_now", scheduled_task_id: task.id))

    expect(action).to have_attributes(action: "fire_scheduled_task_now", payload: { "scheduled_task_id" => task.id })
    expect(action.confirm!).to be true
    expect(ScheduledTasks::Fire).to have_received(:new).with(task)
  end

  it "rejects fire-now proposals without repository write access" do
    task = scheduled_task
    repository.repository_memberships.find_by!(user: user).update!(role: "read")

    response = call_tool("fire_scheduled_task_now", scheduled_task_id: task.id)

    expect(response.dig(:result, :isError)).to be true
    expect(text(response)).to include("write access")
    expect(chat_session.pending_actions).to be_empty
  end

  it "re-checks repository write access when a fire-now action is confirmed" do
    task = scheduled_task
    action = pending_action_from(call_tool("fire_scheduled_task_now", scheduled_task_id: task.id))
    repository.repository_memberships.find_by!(user: user).update!(role: "read")

    expect(ScheduledTasks::Fire).not_to receive(:new)
    expect { action.confirm! }.to raise_error(ArgumentError, /write access/)
  end

  it "lets an admin create and confirm firing another user's scheduled task" do
    admin = Factories.user(admin: true)
    owner = Factories.user
    owner_repository = Factories.repository(user: owner)
    task = ScheduledTasks::Task.create!(
      repository: owner_repository,
      user: owner,
      kind: "cron",
      name: "Owner task",
      prompt: "Review the repository.",
      cron_expression: "0 9 * * *",
      pr_pileup_policy: "skip"
    )
    admin_session = ChatSession.create!(user: admin)
    admin_server = MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ ScheduledTasks::McpTools::FireScheduledTaskNowTool ],
      server_context: { chat_session: admin_session }
    )
    result = ScheduledTasks::Fire::Result.new(
      job: Factories.job_record(user: owner, repository: owner_repository, kind: "cron", scheduled_task_id: task.id, issue_number: nil),
      skipped: false,
      reason: nil
    )
    allow(ScheduledTasks::Fire).to receive(:new).with(task).and_return(instance_double(ScheduledTasks::Fire, call: result))

    raw = admin_server.handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: "fire_scheduled_task_now", arguments: { scheduled_task_id: task.id } }
    }.to_json)
    response = JSON.parse(raw, symbolize_names: true)
    action_id = JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true).fetch(:pending_action_id)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(admin_session.pending_actions.find(action_id).confirm!).to be true
    expect(ScheduledTasks::Fire).to have_received(:new).with(task)
  end

  it "creates and confirms a create_repo_document action" do
    response = call_tool("create_repo_document", repository_id: repository.id, title: "Runbook", body: "Ship safely.")
    action = pending_action_from(response)

    expect(action).to have_attributes(
      action: "create_repo_document",
      payload: { "repository_id" => repository.id, "title" => "Runbook", "body" => "Ship safely." }
    )

    expect {
      expect(action.confirm!).to be true
    }.to change { repository.repository_documents.count }.by(1)

    document = repository.repository_documents.last
    expect(document).to have_attributes(user: user, title: "Runbook", kind: "file")
    expect(document.file.download).to eq("Ship safely.")
  end

  it "creates and confirms a delete_repo_document action" do
    document = repository.repository_documents.build(user: user, kind: "file", title: "Old notes")
    document.file.attach(io: StringIO.new("old"), filename: "old.txt", content_type: "text/plain")
    document.save!

    action = pending_action_from(call_tool("delete_repo_document", document_id: document.id))

    expect(action).to have_attributes(action: "delete_repo_document", payload: { "document_id" => document.id, "title" => "Old notes" })
    expect(action.confirm!).to be true
    expect(Document.exists?(document.id)).to be false
  end

  it "creates and confirms a poll_job_feedback action" do
    job = Factories.job_record(repository: repository, state: "implemented", pr_number: 42)

    action = pending_action_from(call_tool("poll_job_feedback", job_id: job.id))

    expect(action).to have_attributes(
      action: "poll_job_feedback",
      payload: {
        "job_id" => job.id,
        "pr_number" => 42,
        "pr_url" => "https://github.com/acme/widgets/pull/42"
      }
    )
    expect(PendingActions::PollJobFeedback.new(action).tool_card_outcome).to eq(
      pr_number: 42,
      pr_url: "https://github.com/acme/widgets/pull/42"
    )
    expect {
      expect(action.confirm!).to be true
    }.to have_enqueued_job(PollPullRequestJob).with(job.id, manual: true)
  end

  it "creates and confirms a check_job_mergeability action" do
    job = Factories.job_record(repository: repository, pr_number: 42)

    action = pending_action_from(call_tool("check_job_mergeability", job_id: job.id))

    expect(action).to have_attributes(action: "check_job_mergeability", payload: { "job_id" => job.id })
    expect {
      expect(action.confirm!).to be true
    }.to have_enqueued_job(PollRebaseJob).with(job.id, bypass_cache: true)
  end

  it "groups and deduplicates incident fan-out polling targets" do
    jobs = [
      Factories.job_record(repository: repository, state: "implemented", pr_number: 42),
      Factories.job_record(repository: repository, issue_number: 43, state: "implemented", pr_number: 43)
    ]

    feedback = payload(call_tool("poll_job_feedback", job_ids: [ jobs.first.id, jobs.first.id, jobs.last.id ]))
    mergeability = payload(call_tool("check_job_mergeability", job_ids: jobs.map(&:id)))

    expect(PendingActionGroup.find(feedback.fetch(:pending_action_group_id)).chat_pending_actions.map { |action| action.payload["job_id"] }).to eq(jobs.map(&:id))
    expect(PendingActionGroup.find(mergeability.fetch(:pending_action_group_id)).chat_pending_actions.map { |action| action.payload["job_id"] }).to eq(jobs.map(&:id))
  end

  it "rejects an inaccessible member without creating a polling group" do
    own_job = Factories.job_record(repository: repository, state: "implemented", pr_number: 42)
    other_user = Factories.user
    other_job = Factories.job_record(user: other_user, repository: Factories.repository(user: other_user), state: "implemented", pr_number: 43)

    response = call_tool("poll_job_feedback", job_ids: [ own_job.id, other_job.id ])

    expect(response.dig(:result, :isError)).to be true
    expect(PendingActionGroup.where(chat_session: chat_session)).to be_empty
  end

  it "creates and confirms a delegate_issue action" do
    client = instance_double(GithubClient)
    allow(GithubClient).to receive(:for).with(repository: repository, user: user).and_return(client)
    allow(client).to receive(:add_label_to_issue)

    action = pending_action_from(call_tool("delegate_issue", repository_id: repository.id, issue_number: 7))

    expect(action).to have_attributes(action: "delegate_issue", payload: { "repository_id" => repository.id, "issue_number" => 7 })
    expect(action.confirm!).to be true
    expect(client).to have_received(:add_label_to_issue).with("acme/widgets", 7, repository.trigger_label)
  end

  it "creates and confirms pause and resume landing queue actions" do
    pause_action = pending_action_from(call_tool("pause_landing_queue"))
    expect(pause_action).to have_attributes(action: "pause_landing_queue", payload: {})
    expect(pause_action.confirm!).to be true
    expect(user.reload.landing_paused).to be true

    resume_action = pending_action_from(call_tool("resume_landing_queue"))
    expect(resume_action).to have_attributes(action: "resume_landing_queue", payload: {})
    expect {
      expect(resume_action.confirm!).to be true
    }.to have_enqueued_job(LandingQueueProcessorJob)
    expect(user.reload.landing_paused).to be false
  end

  it "creates and confirms pause and resume landing queue actions without an attached repository" do
    repositoryless_chat_session = ChatSession.create!(user: user)
    allow(self).to receive(:chat_session).and_return(repositoryless_chat_session)

    pause_action = pending_action_from(call_tool("pause_landing_queue"))
    expect(pause_action).to have_attributes(action: "pause_landing_queue", payload: {}, repository: nil)
    expect(pause_action.confirm!).to be true
    expect(user.reload.landing_paused).to be true

    resume_action = pending_action_from(call_tool("resume_landing_queue"))
    expect(resume_action).to have_attributes(action: "resume_landing_queue", payload: {}, repository: nil)
    expect {
      expect(resume_action.confirm!).to be true
    }.to have_enqueued_job(LandingQueueProcessorJob)
    expect(user.reload.landing_paused).to be false
  end

  it "rejects cross-user jobs at tool call time" do
    other_user = Factories.user
    other_job = Factories.job_record(user: other_user, repository: Factories.repository(user: other_user))

    %w[reopen_job poll_job_feedback check_job_mergeability].each do |tool_name|
      response = call_tool(tool_name, job_id: other_job.id)

      expect(response.dig(:result, :isError)).to be true
      expect(text(response)).to include("job not found")
    end
  end

  it "rejects reopen_job job_ids containing a cross-user job at tool call time" do
    other_user = Factories.user
    other_job = Factories.job_record(user: other_user, repository: Factories.repository(user: other_user))
    own_job = Factories.job_record(repository: repository, state: "closed")

    response = call_tool("reopen_job", job_ids: [ own_job.id, other_job.id ])

    expect(response.dig(:result, :isError)).to be true
    expect(text(response)).to include("job not found")
    expect(PendingActionGroup.count).to eq(0)
  end

  it "allows an admin to check mergeability for another user's job" do
    admin = Factories.user(admin: true)
    other_job = Factories.job_record(repository: Factories.repository(user: Factories.user), pr_number: 99)
    admin_session = ChatSession.create!(user: admin)
    admin_server = MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ Mcp::Tools::CheckJobMergeabilityTool ],
      server_context: { chat_session: admin_session }
    )

    raw = admin_server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "check_job_mergeability", arguments: { job_id: other_job.id } } }.to_json)
    response = JSON.parse(raw, symbolize_names: true)

    expect(response.dig(:result, :isError)).to be_falsey
    action = admin_session.pending_actions.find(JSON.parse(response.dig(:result, :content, 0, :text), symbolize_names: true).fetch(:pending_action_id))
    expect(action).to have_attributes(action: "check_job_mergeability", payload: { "job_id" => other_job.id })
    expect { action.confirm!(user: admin) }.to have_enqueued_job(PollRebaseJob).with(other_job.id, bypass_cache: true)
  end

  it "rejects cross-user scheduled tasks at tool call time" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user)
    other_task = ScheduledTasks::Task.create!(repository: other_repo,
      user: other_user,
      kind: "cron",
      name: "Other task",
      prompt: "Ignore this.",
      cron_expression: "0 8 * * *",
      pr_pileup_policy: "skip"
    )

    response = call_tool("fire_scheduled_task_now", scheduled_task_id: other_task.id)

    expect(response.dig(:result, :isError)).to be true
    expect(text(response)).to include("scheduled task not found")
  end

  it "rejects cross-user repositories at tool call time" do
    other_repository = Factories.repository(user: Factories.user)

    %w[create_repo_document delegate_issue].each do |tool_name|
      args = tool_name == "create_repo_document" ? { repository_id: other_repository.id, title: "Nope", body: "Nope" } : { repository_id: other_repository.id, issue_number: 1 }
      response = call_tool(tool_name, args)

      expect(response.dig(:result, :isError)).to be true
      expect(text(response)).to include("repository not found")
    end
  end

  it "rejects cross-user documents at tool call time" do
    other_user = Factories.user
    other_repository = Factories.repository(user: other_user)
    other_document = other_repository.repository_documents.build(user: other_user, kind: "file", title: "Other notes")
    other_document.file.attach(io: StringIO.new("other"), filename: "other.txt", content_type: "text/plain")
    other_document.save!

    response = call_tool("delete_repo_document", document_id: other_document.id)

    expect(response.dig(:result, :isError)).to be true
    expect(text(response)).to include("document not found")
  end
end
