require "rails_helper"

RSpec.describe "Mcp::Tools access control", :full_chat_access do
  # Consume the first-user admin-promotion slot so subsequent users are not auto-promoted.
  let_it_be(:_bootstrap_admin) { Factories.user(admin: true) }

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }

  def server_for(*tools)
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: tools,
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(tool, name, arguments = {})
    raw = server_for(tool).handle_json({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: { name: name, arguments: arguments }
    }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def text(response)
    response.dig(:result, :content, 0, :text)
  end

  def payload(response)
    JSON.parse(text(response), symbolize_names: true)
  end

  def expect_not_authorized(response)
    expect(response.dig(:result, :isError)).to be(true)
    expect(payload(response)).to eq(error: "not_authorized")
  end

  def other_user_job
    Factories.job_with_run(repository: Factories.repository(user: Factories.user))
  end

  it "cannot attach a repository owned by another user" do
    other_repository = Factories.repository(user: Factories.user, owner: "other", name: "private")

    response = call_tool(Mcp::Tools::AttachRepositoryTool, "attach_repository", slug: other_repository.slug)

    expect(response.dig(:result, :isError)).to be(true)
    expect(text(response)).to include("is not configured for this user")
    expect(chat_session.attached_repositories).not_to include(other_repository)
  end

  context "when the current user is a repository member" do
    let_it_be(:owner) { Factories.user }
    let_it_be(:shared_repository) { Factories.repository(user: owner, owner: "shared", name: "repo") }
    let_it_be(:member) { Factories.user(admin: false) }
    let(:chat_session) { ChatSession.create!(user: member, repository: shared_repository) }

    before do
      shared_repository.repository_memberships.create!(user: member, role: "read")
    end

    it "can attach the shared repository" do
      allow(ChatWorkspace).to receive(:attach_repository!)
        .with(chat_session, shared_repository)
        .and_return(Pathname.new("/tmp/chat-workspace/shared/repo"))

      response = call_tool(Mcp::Tools::AttachRepositoryTool, "attach_repository", slug: shared_repository.slug)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response)[:repository]).to include(id: shared_repository.id, slug: shared_repository.slug)
    end

    it "lists the shared repository" do
      response = call_tool(Mcp::Tools::ListRepositoriesTool, "list_repositories")

      expect(response.dig(:result, :isError)).to be_falsey
      listed_ids = payload(response)[:repositories].map { |repo| repo[:id] }
      expect(listed_ids).to include(shared_repository.id)
    end

    it "lists and searches Jobs on the shared repository" do
      job = Factories.job_with_run(repository: shared_repository, issue_title: "Shared planning work")

      list_response = call_tool(Mcp::Tools::ListJobsTool, "list_jobs")
      search_response = call_tool(Mcp::Tools::SearchJobsTool, "search_jobs", query: "Shared planning")

      expect(list_response.dig(:result, :isError)).to be_falsey
      expect(payload(list_response)[:jobs].map { |item| item[:id] }).to include(job.id)
      expect(search_response.dig(:result, :isError)).to be_falsey
      expect(payload(search_response)[:results].map { |item| item[:id] }).to include(job.id)
    end

    it "lists and reads Epics on the shared repository" do
      epic = Factories.epic(user: owner, repository: shared_repository)

      list_response = call_tool(Mcp::Tools::ListEpicsTool, "list_epics")
      read_response = call_tool(Mcp::Tools::ReadEpicTool, "read_epic", id: epic.id)

      expect(list_response.dig(:result, :isError)).to be_falsey
      expect(payload(list_response)[:epics].map { |item| item[:id] }).to include(epic.id)
      expect(read_response.dig(:result, :isError)).to be_falsey
      expect(payload(read_response)[:epic]).to include(id: epic.id)
    end

    it "reads Job, Workflow, and Run resources on the shared repository" do
      job = Factories.job_with_run(repository: shared_repository)

      job_response = call_tool(Mcp::Tools::ReadJobTool, "read_job", job_id: job.id)
      workflow_response = call_tool(Mcp::Tools::ReadWorkflowTool, "read_workflow", workflow_id: job.latest_workflow.id)
      run_response = call_tool(Mcp::Tools::ReadRunTranscriptTool, "read_run_transcript", run_id: job.initial_run.id)

      expect(job_response.dig(:result, :isError)).to be_falsey
      expect(payload(job_response)[:job]).to include(id: job.id)
      expect(workflow_response.dig(:result, :isError)).to be_falsey
      expect(run_response.dig(:result, :isError)).to be_falsey
    end
  end

  it "cannot detach a repository attached only to another chat session" do
    unattached_repository = Factories.repository(user: user, owner: "acme", name: "gizmos")
    other_chat_session = ChatSession.create!(user: user)
    other_chat_session.chat_attachments.create!(attachable: unattached_repository)

    response = call_tool(Mcp::Tools::DetachRepositoryTool, "detach_repository", slug: unattached_repository.slug)

    expect(response.dig(:result, :isError)).to be(true)
    expect(text(response)).to include("is not attached to this chat")
    expect(other_chat_session.reload.attached_repositories).to include(unattached_repository)
  end

  it "cannot attach another user's Epic to a chat session" do
    epic = Factories.epic(user: Factories.user)

    attachment = chat_session.chat_attachments.build(attachable: epic)

    expect(attachment).not_to be_valid
    expect(attachment.errors[:attachable]).to include("must belong to the chat session user")
  end

  it "cannot read a job belonging to another user" do
    inaccessible_job = other_user_job
    inaccessible_job.recovery_interventions.create!(
      actor_type: "agent", actor_display: "Private agent", origin: "mcp_retry_job",
      action: "repair", recovery_kind: "measured_failure", recovery_mode: "failed_step",
      guidance: "Private recovery guidance", failure_evidence: {}, performed_at: Time.current
    )
    response = call_tool(Mcp::Tools::ReadJobTool, "read_job", job_id: inaccessible_job.id)

    expect_not_authorized(response)
  end

  it "cannot read an Epic belonging to another user" do
    epic = Factories.epic(user: Factories.user)

    response = call_tool(Mcp::Tools::ReadEpicTool, "read_epic", id: epic.id)

    expect_not_authorized(response)
  end

  it "cannot list workflows for another user's job" do
    response = call_tool(Mcp::Tools::ListJobWorkflowsTool, "list_job_workflows", job_id: other_user_job.id)

    expect_not_authorized(response)
  end

  it "cannot read another user's workflow" do
    inaccessible_workflow = other_user_job.latest_workflow
    inaccessible_workflow.set_artifact!(GraderLoopProgress::STOP_ARTIFACT_KEY, {
      "reason" => GraderLoopProgress::NO_PROGRESS_REASON,
      "explanation" => "Private recovery explanation"
    })
    response = call_tool(Mcp::Tools::ReadWorkflowTool, "read_workflow", workflow_id: inaccessible_workflow.id)

    expect_not_authorized(response)
  end

  it "cannot read another user's run transcript" do
    response = call_tool(Mcp::Tools::ReadRunTranscriptTool, "read_run_transcript", run_id: other_user_job.initial_run.id)

    expect_not_authorized(response)
  end

  it "cannot list artifacts on another user's workflow" do
    response = call_tool(Mcp::Tools::ListArtifactsTool, "list_artifacts", workflow_id: other_user_job.latest_workflow.id)

    expect_not_authorized(response)
  end

  it "cannot read an artifact on another user's workflow" do
    response = call_tool(Mcp::Tools::ReadArtifactTool, "read_artifact", workflow_id: other_user_job.latest_workflow.id, type: "visual_review_screenshot")

    expect_not_authorized(response)
  end

  it "cannot read another user's job diff" do
    response = call_tool(Mcp::Tools::GetJobDiffTool, "get_job_diff", job_id: other_user_job.id)

    expect_not_authorized(response)
  end

  it "cannot add a tag to another user's job" do
    tag = Factories.tag(user: user)

    response = call_tool(Mcp::Tools::AddJobTagTool, "add_job_tag", job_id: other_user_job.id, tag_id: tag.id)

    expect_not_authorized(response)
  end

  it "cannot remove a tag from another user's job" do
    tag = Factories.tag(user: user)

    response = call_tool(Mcp::Tools::RemoveJobTagTool, "remove_job_tag", job_id: other_user_job.id, tag_id: tag.id)

    expect_not_authorized(response)
  end

  it "cannot request cancellation for another user's job" do
    response = call_tool(Mcp::Tools::CancelJobTool, "cancel_job", job_id: other_user_job.id, reason: "No longer needed.")

    expect_not_authorized(response)
    expect(chat_session.pending_actions).to be_empty
  end

  it "cannot request successful close for another user's job" do
    response = call_tool(Mcp::Tools::CloseJobSuccessfullyTool, "close_job_successfully", job_id: other_user_job.id, closure_reason: "not_needed")

    expect_not_authorized(response)
    expect(chat_session.pending_actions).to be_empty
  end

  it "cannot request retry for another user's job" do
    response = call_tool(Mcp::Tools::RetryJobTool, "retry_job", job_id: other_user_job.id)

    expect_not_authorized(response)
    expect(chat_session.pending_actions).to be_empty
  end

  it "cannot request a base refresh retry for another user's job" do
    response = call_tool(
      Mcp::Tools::BaseRefreshRetryJobTool,
      "base_refresh_retry_job",
      job_id: other_user_job.id,
      source_workflow_id: 123,
      reason: "Refresh base"
    )

    expect_not_authorized(response)
    expect(chat_session.pending_actions).to be_empty
  end

  it "cannot request rebase for another user's job" do
    response = call_tool(Mcp::Tools::RebaseJobTool, "rebase_job", job_id: other_user_job.id, reason: "Check access denial.")

    expect_not_authorized(response)
    expect(chat_session.pending_actions).to be_empty
  end

  it "cannot submit chat feedback for another user's job" do
    response = call_tool(Mcp::Tools::SubmitChatFeedbackTool, "submit_chat_feedback", job_id: other_user_job.id, feedback: "Change this.")

    expect_not_authorized(response)
    expect(chat_session.pending_actions).to be_empty
  end

  it "reads PRs with the current user's GitHub credentials" do
    user.update!(github_token: "ghp_reader")
    url = "https://api.github.com/repos/#{repository.slug}/pulls/12"
    headers = { "Authorization" => "token ghp_reader" }
    metadata = stub_request(:get, url).with(headers: headers.merge("Accept" => "application/vnd.github.v3+json"))
      .to_return_json(body: { number: 12, title: "Fix it", body: "Body", state: "open", html_url: "https://github.example/pr/12" })
    diff = stub_request(:get, url).with(headers: headers.merge("Accept" => "application/vnd.github.v3.diff"))
      .to_return(body: "diff --git a/file b/file\n")

    response = call_tool(Mcp::Tools::ReadPrTool, "read_pr", pr_number: 12)

    expect(response.dig(:result, :isError)).to be_falsey
    expect(metadata).to have_been_requested
    expect(diff).to have_been_requested
    expect(payload(response)[:pr]).to include(number: 12, title: "Fix it")
  end

  it "does not resolve proposal target repositories outside the current user's active repositories" do
    other_repository = Factories.repository(user: Factories.user, owner: "other", name: "private")

    response = call_tool(
      Mcp::Tools::ProposeJobTool,
      "propose_job",
      title: "Ship a change",
      description: "Do the work.",
      repo: other_repository.slug,
      planned_execution: { capabilities: { os: [ "linux" ] } }
    )

    expect(response.dig(:result, :isError)).to be(true)
    expect(text(response)).to include("repository not found")
  end

  context "when the current user is an admin" do
    let(:user) { Factories.user(admin: true) }

    def other_user_job
      Factories.job_with_run(repository: Factories.repository(user: Factories.user))
    end

    it "can read a job belonging to another user" do
      job = other_user_job

      response = call_tool(Mcp::Tools::ReadJobTool, "read_job", job_id: job.id)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response)[:job]).to include(id: job.id)
    end

    it "can read an Epic belonging to another user" do
      epic = Factories.epic(user: Factories.user)

      response = call_tool(Mcp::Tools::ReadEpicTool, "read_epic", id: epic.id)

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response)[:epic]).to include(id: epic.id)
    end

    it "lists jobs across all users" do
      own_job = Factories.job_with_run(repository: repository, issue_number: 10)
      other_job = other_user_job

      response = call_tool(Mcp::Tools::ListJobsTool, "list_jobs")

      expect(response.dig(:result, :isError)).to be_falsey
      listed_ids = payload(response)[:jobs].map { |j| j[:id] }
      expect(listed_ids).to include(own_job.id, other_job.id)
    end

    it "searches jobs across all users" do
      other_job = Factories.job_with_run(repository: Factories.repository(user: Factories.user), issue_number: 11, issue_title: "Admin search target")

      response = call_tool(Mcp::Tools::SearchJobsTool, "search_jobs", query: "Admin search target")

      expect(response.dig(:result, :isError)).to be_falsey
      listed_ids = payload(response)[:results].map { |j| j[:id] }
      expect(listed_ids).to include(other_job.id)
    end

    it "lists epics across all users" do
      own_epic = Factories.epic(user: user, repository: repository)
      other_epic = Factories.epic(user: Factories.user)

      response = call_tool(Mcp::Tools::ListEpicsTool, "list_epics")

      expect(response.dig(:result, :isError)).to be_falsey
      listed_ids = payload(response)[:epics].map { |e| e[:id] }
      expect(listed_ids).to include(own_epic.id, other_epic.id)
    end

    it "lists repositories across all users" do
      other_repository = Factories.repository(user: Factories.user)

      response = call_tool(Mcp::Tools::ListRepositoriesTool, "list_repositories")

      expect(response.dig(:result, :isError)).to be_falsey
      listed_ids = payload(response)[:repositories].map { |r| r[:id] }
      expect(listed_ids).to include(repository.id, other_repository.id)
    end

    it "can list workflows for another user's job" do
      job = other_user_job

      response = call_tool(Mcp::Tools::ListJobWorkflowsTool, "list_job_workflows", job_id: job.id)

      expect(response.dig(:result, :isError)).to be_falsey
    end

    it "can read another user's workflow" do
      job = other_user_job

      response = call_tool(Mcp::Tools::ReadWorkflowTool, "read_workflow", workflow_id: job.latest_workflow.id)

      expect(response.dig(:result, :isError)).to be_falsey
    end

    it "can read another user's run transcript" do
      job = other_user_job

      response = call_tool(Mcp::Tools::ReadRunTranscriptTool, "read_run_transcript", run_id: job.initial_run.id)

      expect(response.dig(:result, :isError)).to be_falsey
    end

    it "can cancel another user's job" do
      job = other_user_job

      response = call_tool(Mcp::Tools::CancelJobTool, "cancel_job", job_id: job.id, reason: "No longer needed.")

      expect(response.dig(:result, :isError)).to be_falsey
    end

    it "can request successful close for another user's job" do
      job = other_user_job

      response = call_tool(Mcp::Tools::CloseJobSuccessfullyTool, "close_job_successfully", job_id: job.id, closure_reason: "not_needed")

      expect(response.dig(:result, :isError)).to be_falsey
    end

    it "can update another user's job" do
      job = other_user_job

      response = call_tool(Mcp::Tools::UpdateJobTool, "update_job", job_id: job.id, title: "Admin updated title")

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response)[:title]).to eq("Admin updated title")
    end

    it "can set priority on another user's job" do
      job = other_user_job

      response = call_tool(Mcp::Tools::SetJobPriorityTool, "set_job_priority", job_id: job.id, priority: "high")

      expect(response.dig(:result, :isError)).to be_falsey
      expect(payload(response)[:new_priority]).to eq("high")
    end

    it "non-admin still gets not_authorized on another user's job" do
      non_admin = Factories.user(admin: false)
      non_admin_chat = ChatSession.create!(user: non_admin, repository: Factories.repository(user: non_admin))
      job = other_user_job

      server = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ Mcp::Tools::ReadJobTool ],
        server_context: { chat_session: non_admin_chat }
      )
      raw = server.handle_json({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "read_job", arguments: { job_id: job.id } }
      }.to_json)
      response = JSON.parse(raw, symbolize_names: true)

      expect(response.dig(:result, :isError)).to be(true)
      expect(payload(response)).to eq(error: "not_authorized")
    end
  end
end
