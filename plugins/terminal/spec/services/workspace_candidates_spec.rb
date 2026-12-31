require "rails_helper"
require_relative "../support/terminal_fixtures"

RSpec.describe Terminal::WorkspaceCandidates, type: :service do
  include TerminalFixtures
  let(:user) { Factories.user }
  let(:other_user) { Factories.user }
  let(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  it "ranks actionable workflows ahead of stale succeeded history" do
    stale_workflow = Factories.job_with_run(
      user: user, repository: repo, issue_title: "Old succeeded work",
      workflow_attrs: { state: "succeeded", cleaned_up_at: 1.day.ago, created_at: 1.minute.ago, updated_at: 1.minute.ago }
    ).workflows.first
    failed_workflow = Factories.job_with_run(
      user: user, repository: repo, issue_title: "Fix deploy",
      workflow_attrs: { state: "failed", created_at: 2.days.ago, updated_at: 2.days.ago }
    ).workflows.first

    workflows = described_class.for(user: user).select { |candidate| candidate[:kind] == "workflow" }
    failed = workflows.find { |candidate| candidate[:workflow_id] == failed_workflow.id }
    stale = workflows.find { |candidate| candidate[:workflow_id] == stale_workflow.id }

    expect(failed).to include(label: a_string_including("Fix deploy"))
    expect(stale).to include(label: a_string_including("Old succeeded work"), default_visible: false)
    expect(workflows.index(failed)).to be < workflows.index(stale)
  end

  it "searches workflow, chat, and worker identity fields" do
    job = Factories.job(user: user, repository: repo, issue_title: "Needle migration")
    workflow = job.workflows.first
    workflow.update!(worker_hostname: "worker-alpha", worker_storage_key: "storage-alpha")
    live_worker_queue!("resume-storage-alpha", hostname: "worker-alpha")
    chat = coding_chat(user: user, repository: repo, title: "Needle chat")
    chat_workspace_path = Rails.root.join("tmp", "spec-chat-workspaces", chat.id.to_s)
    FileUtils.mkdir_p(chat_workspace_path)
    chat.update!(workspace_path: chat_workspace_path.to_s, coding_checkout_branch: "needle-branch")

    payload = described_class.for(user: user, query: "storage-alpha")
    expect(payload).to include(hash_including(kind: "workflow", workflow_id: workflow.id))
    expect(payload).to include(hash_including(kind: "worker", worker_storage_key: "storage-alpha"))

    chat_payload = described_class.for(user: user, query: "needle-branch")
    expect(chat_payload).to include(hash_including(kind: "chat", chat_session_id: chat.id))
  ensure
    FileUtils.rm_rf(chat_workspace_path) if chat_workspace_path
  end

  it "does not emit chat candidates without a recorded workspace path" do
    coding_chat(user: user, repository: repo, title: "Unmaterialized chat")

    payload = described_class.for(user: user, query: "unmaterialized")

    expect(payload).to be_empty
  end

  it "does not emit chat candidates whose recorded workspace path is not materialized on disk" do
    chat = coding_chat(user: user, repository: repo, title: "Missing directory")
    chat.update!(workspace_path: Rails.root.join("tmp", "missing-chat-workspace-#{chat.id}").to_s)

    payload = described_class.for(user: user, query: "missing directory")

    expect(payload).to be_empty
  end

  it "does not emit group chats hidden by the current participant" do
    owner = Factories.user
    chat = coding_chat(user: owner, conversation_kind: "group", title: "Hidden shared chat")
    chat.chat_participants.create!(user: user, role: "member", hidden_at: Time.current)
    chat_workspace_path = Rails.root.join("tmp", "spec-chat-workspaces", chat.id.to_s)
    FileUtils.mkdir_p(chat_workspace_path)
    chat.update!(workspace_path: chat_workspace_path.to_s)

    payload = described_class.for(user: user, query: "hidden shared")

    expect(payload).to be_empty
  ensure
    FileUtils.rm_rf(chat_workspace_path) if chat_workspace_path
  end

  def run_query_count(workflow_ids)
    queries = []
    callback = lambda do |event|
      queries << event.payload[:sql] if event.payload[:sql].to_s.match?(/\b(?:FROM|JOIN) [`"]?runs\b/i)
    end

    candidates = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.for(user: user)
    end
    workflow_ids.each do |id|
      expect(candidates).to include(hash_including(workflow_id: id, queue_name: "resume-storage-alpha"))
    end
    queries.size
  end

  it "batch-computes workflow routing without querying runs per workflow" do
    live_worker_queue!("resume-storage-alpha", hostname: "worker-alpha")
    create_workflow = lambda do |index|
      job = Factories.job(user: user, repository: repo, issue_title: "Workflow #{index}")
      workflow = job.workflows.first
      workflow.update!(worker_hostname: "worker-alpha", worker_storage_key: "storage-alpha")
      workflow.id
    end

    ids = [ create_workflow.call(1) ]
    one = run_query_count(ids)
    ids.concat((2..5).map(&create_workflow))

    expect(run_query_count(ids)).to be <= one
  end

  it "does not expose another user's workflows or chats" do
    other_repo = Factories.repository(user: other_user, owner: "other", name: "repo")
    Factories.job(user: other_user, repository: other_repo, issue_title: "Private workflow")
    private_chat = coding_chat(user: other_user, repository: other_repo, title: "Private chat")
    private_chat.update!(workspace_path: Rails.root.to_s)

    payload = described_class.for(user: user, query: "private")

    expect(payload).to be_empty
  end
end
