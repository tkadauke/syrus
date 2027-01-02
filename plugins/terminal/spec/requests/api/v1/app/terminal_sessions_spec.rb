require "rails_helper"
require_relative "../../../../support/terminal_fixtures"

RSpec.describe "App API terminal sessions", type: :request do
  include TerminalFixtures
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:other_user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job) { Factories.job(user: user, repository: repo, issue_number: 42, issue_title: "Build terminal UI") }
  let_it_be(:workflow) { job.workflows.first }

  before do
    PluginRecord.find_or_create_by!(name: "terminal").update!(enabled: true, disableable: true)
  end

  def parse_body = JSON.parse(response.body)

  def workflow_workspace_path(workflow)
    WorkflowWorkspace.path_for(workflow)
  end

  def create_workflow_workspace!(workflow)
    FileUtils.mkdir_p(workflow_workspace_path(workflow))
  end

  it "returns 404 for every endpoint when the terminal plugin is disabled" do
    sign_in_as(user)
    session = terminal_session(user: user)
    PluginRecord.find_by!(name: "terminal").update!(enabled: false)

    get "/api/v1/app/terminal_sessions"
    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("plugin_disabled")

    post "/api/v1/app/terminal_sessions", params: {}, as: :json
    expect(response).to have_http_status(:not_found)

    get "/api/v1/app/terminal_sessions/#{session.id}"
    expect(response).to have_http_status(:not_found)

    delete "/api/v1/app/terminal_sessions/#{session.id}", as: :json
    expect(response).to have_http_status(:not_found)

    post "/api/v1/app/terminal_sessions/#{session.id}/kill", as: :json
    expect(response).to have_http_status(:not_found)
  end

  it "returns 401 for every endpoint when unauthenticated" do
    session = terminal_session(user: user)

    get "/api/v1/app/terminal_sessions"
    expect(response).to have_http_status(:unauthorized)

    post "/api/v1/app/terminal_sessions", params: {}, as: :json
    expect(response).to have_http_status(:unauthorized)

    get "/api/v1/app/terminal_sessions/#{session.id}"
    expect(response).to have_http_status(:unauthorized)

    delete "/api/v1/app/terminal_sessions/#{session.id}", as: :json
    expect(response).to have_http_status(:unauthorized)

    post "/api/v1/app/terminal_sessions/#{session.id}/kill", as: :json
    expect(response).to have_http_status(:unauthorized)
  end

  it "forbids non-admin users from creating terminal sessions" do
    Factories.user(admin: true)
    member = Factories.user(admin: false)
    sign_in_as(member)

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { name: "Scratch" } }, as: :json
    }.not_to change { Terminal::Session.count }

    expect(response).to have_http_status(:forbidden)
  end

  it "lists current-user running sessions and structured terminal workspace candidates" do
    sign_in_as(user)
    workflow.update!(state: "failed", worker_hostname: "worker-a", worker_storage_key: "storage-a")
    live_worker_queue!("resume-storage-a", hostname: "worker-a")
    older = terminal_session(user: user, name: "Older", working_directory: "/tmp/older", started_at: 2.hours.ago)
    newer = terminal_session(user: user, workflow: workflow, name: "Newer", working_directory: "/tmp/newer", relay_address: "127.0.0.1:4000", started_at: 1.hour.ago)
    terminal_session(user: user, name: "Done", working_directory: "/tmp/done", started_at: 3.hours.ago, finished_at: 1.hour.ago, outcome: "exited")
    terminal_session(user: other_user, name: "Other", working_directory: "/tmp/other")

    get "/api/v1/app/terminal_sessions"

    expect(response).to have_http_status(:ok)
    rows = parse_body.fetch("sessions")
    ids = rows.pluck("id")
    expect(ids).to match_array(Terminal::Session.where(user: user, finished_at: nil).ids)
    expect(ids.index(newer.id)).to be < ids.index(older.id)
    expect(rows.find { |row| row["id"] == newer.id }).to include(
      "name" => "Newer",
      "working_directory" => "/tmp/newer",
      "relay_address" => "127.0.0.1:4000",
      "workflow_id" => workflow.id
    )
    rows.each { |row| expect(row).not_to have_key("auth_token") }
    expect(parse_body).not_to have_key("workspaces")

    get "/api/v1/app/terminal_sessions/workspaces"
    expect(response).to have_http_status(:ok)

    candidate = parse_body["workspaces"].find { |row| row["kind"] == "workflow" && row["id"] == workflow.id }
    expect(candidate).to include(
      "id" => workflow.id,
      "label" => "WF-#{workflow.id} - Build terminal UI",
      "working_directory" => workflow_workspace_path(workflow).to_s,
      "kind" => "workflow",
      "section" => "interesting_workflows",
      "section_title" => "Interesting workflows",
      "worker_hostname" => "worker-a",
      "worker_storage_key" => "storage-a",
      "queue_name" => "resume-storage-a",
      "available" => true
    )
    expect(parse_body["workspaces"]).to include(
      hash_including(
        "label" => "Scratch on worker-a",
        "kind" => "worker",
        "section" => "workers",
        "worker_hostname" => "worker-a",
        "worker_storage_key" => "storage-a",
        "queue_name" => "resume-storage-a"
      )
    )
  end

  it "answers an unchanged sessions poll with 304 and filters workspaces by query" do
    sign_in_as(user)
    terminal_session(user: user)

    get "/api/v1/app/terminal_sessions"
    etag = response.headers["ETag"]
    expect(etag).to be_present

    get "/api/v1/app/terminal_sessions", headers: { "If-None-Match" => etag }
    expect(response).to have_http_status(:not_modified)

    get "/api/v1/app/terminal_sessions/workspaces", params: { query: "zzz-no-such-workspace" }
    expect(response).to have_http_status(:ok)
    expect(parse_body["workspaces"]).to eq([])
  end

  it "creates a workflow-scoped terminal session from a candidate and enqueues the relay job on its storage route" do
    sign_in_as(user)
    workflow.update!(worker_hostname: "worker-a", worker_storage_key: "storage-a")
    live_worker_queue!("resume-storage-a", hostname: "worker-a")

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { candidate_key: "workflow:#{workflow.id}", name: "Workspace shell", working_directory: "/ignored" } }, as: :json
    }.to change { Terminal::Session.count }.by(1)
      .and have_enqueued_job(TerminalSessionJob).on_queue("resume-storage-a")

    session = Terminal::Session.last
    expect(response).to have_http_status(:created)
    expect(session.user).to eq(user)
    expect(session.workflow).to eq(workflow)
    expect(session.working_directory).to eq(workflow_workspace_path(workflow).to_s)
    expect(session.worker_hostname).to eq("worker-a")
    expect(session.worker_storage_key).to eq("storage-a")
    expect(session.queue_name).to eq("resume-storage-a")
    expect(session.workspace_kind).to eq("workflow")
    expect(session.auth_token).to match(/\A\h{64}\z/)
    expect(parse_body["session"]).to include(
      "id" => session.id,
      "name" => "Workspace shell",
      "working_directory" => workflow_workspace_path(workflow).to_s,
      "workflow_id" => workflow.id,
      "worker_storage_key" => "storage-a",
      "queue_name" => "resume-storage-a"
    )
    expect(parse_body["session"]).not_to have_key("auth_token")
  end

  it "creates a worker scratch terminal from a candidate and routes it to the selected storage queue" do
    sign_in_as(user)
    live_worker_queue!("resume-storage-b", hostname: "worker-b")

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { candidate_key: "worker:worker-b:storage-b" } }, as: :json
    }.to change { Terminal::Session.count }.by(1)
      .and have_enqueued_job(TerminalSessionJob).on_queue("resume-storage-b")

    session = Terminal::Session.last
    expect(response).to have_http_status(:created)
    expect(session.name).to eq("Scratch on worker-b")
    expect(session.working_directory).to eq(Rails.root.to_s)
    expect(session.workflow).to be_nil
    expect(session.worker_hostname).to eq("worker-b")
    expect(session.worker_storage_key).to eq("storage-b")
    expect(session.workspace_kind).to eq("worker")
  end

  it "creates a chat workspace terminal from a candidate" do
    sign_in_as(user)
    chat = coding_chat(user: user, repository: repo, title: "Fix terminal picker")
    chat_workspace_path = Rails.root.join("tmp", "spec-chat-workspaces", chat.id.to_s)
    FileUtils.mkdir_p(chat_workspace_path)
    chat.update!(workspace_path: chat_workspace_path.to_s, coding_checkout_branch: "main")

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { candidate_key: "chat:#{chat.id}" } }, as: :json
    }.to change { Terminal::Session.count }.by(1)
      .and have_enqueued_job(TerminalSessionJob).on_queue("chat")

    session = Terminal::Session.last
    expect(response).to have_http_status(:created)
    expect(session.chat_session).to eq(chat)
    expect(session.name).to eq("Chat ##{chat.id} - Fix terminal picker")
    expect(session.working_directory).to eq(chat_workspace_path.to_s)
    expect(session.workspace_kind).to eq("chat")
  ensure
    FileUtils.rm_rf(chat_workspace_path) if chat_workspace_path
  end

  it "does not create a terminal session for an unmaterialized chat workspace candidate" do
    sign_in_as(user)
    chat = coding_chat(user: user, repository: repo, title: "Unmaterialized chat")
    chat.update!(workspace_path: Rails.root.join("tmp", "missing-chat-workspace-#{chat.id}").to_s)

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { candidate_key: "chat:#{chat.id}" } }, as: :json
    }.not_to change { Terminal::Session.count }

    expect(response).to have_http_status(:not_found)
  end

  it "does not create a terminal session from another user's chat candidate" do
    sign_in_as(user)
    chat = coding_chat(user: other_user, repository: Factories.repository(user: other_user), title: "Other chat", workspace_path: Rails.root.to_s)

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { candidate_key: "chat:#{chat.id}" } }, as: :json
    }.not_to change { Terminal::Session.count }

    expect(response).to have_http_status(:not_found)
  end

  it "rejects a workflow-scoped terminal session when the workspace was cleaned up" do
    sign_in_as(user)
    create_workflow_workspace!(workflow)
    workflow.update!(cleaned_up_at: Time.current)

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { workflow_id: workflow.id, name: "Workspace shell" } }, as: :json
    }.not_to change { Terminal::Session.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body["error"]).to include("code" => "validation_failed", "message" => Terminal::WorkspaceAvailability::CLEANED_UP_REASON)
  end

  it "rejects a workflow-scoped terminal session when the local workspace path is missing" do
    sign_in_as(user)
    FileUtils.rm_rf(workflow_workspace_path(workflow))

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { workflow_id: workflow.id, name: "Workspace shell" } }, as: :json
    }.not_to change { Terminal::Session.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body["error"]).to include("code" => "validation_failed", "message" => Terminal::WorkspaceAvailability::MISSING_PATH_REASON)
  end

  it "rejects a workflow-scoped terminal session when the owning storage queue is dead" do
    sign_in_as(user)
    workflow.update!(worker_storage_key: "storage-dead")

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { workflow_id: workflow.id, name: "Workspace shell" } }, as: :json
    }.not_to change { Terminal::Session.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body["error"]).to include("code" => "validation_failed", "message" => Terminal::WorkspaceAvailability::DEAD_STORAGE_REASON)
  end

  it "rejects a workflow-scoped terminal session when the owning remote worker is dead" do
    sign_in_as(user)
    workflow.update!(worker_hostname: "syrus-worker-dead")

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { workflow_id: workflow.id, name: "Workspace shell" } }, as: :json
    }.not_to change { Terminal::Session.count }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body["error"]).to include("code" => "validation_failed", "message" => Terminal::WorkspaceAvailability::DEAD_WORKER_REASON)
  end

  it "routes a workflow-scoped terminal session to the live owning storage queue" do
    sign_in_as(user)
    workflow.update!(worker_storage_key: "storage-a")
    live_worker_queue!("resume-storage-a")

    expect {
      post "/api/v1/app/terminal_sessions", params: { terminal_session: { workflow_id: workflow.id, name: "Workspace shell" } }, as: :json
    }.to change { Terminal::Session.count }.by(1)
      .and have_enqueued_job(TerminalSessionJob).on_queue("resume-storage-a")

    expect(response).to have_http_status(:created)
    expect(Terminal::Session.last.working_directory).to eq(workflow_workspace_path(workflow).to_s)
  end

  it "uses the scratch working directory when no workflow is supplied" do
    sign_in_as(user)

    post "/api/v1/app/terminal_sessions", params: { terminal_session: { name: "Scratch" } }, as: :json
    expect(response).to have_http_status(:created)
    expect(Terminal::Session.last.working_directory).to eq(Rails.root.to_s)
  end

  it "ignores a caller-supplied scratch working directory" do
    sign_in_as(user)

    post "/api/v1/app/terminal_sessions", params: { terminal_session: { name: "Scratch", working_directory: "/etc" } }, as: :json

    expect(response).to have_http_status(:created)
    expect(Terminal::Session.last.working_directory).to eq(Rails.root.to_s)
  end

  it "logs the open_count badge poll once as the terminal controller action" do
    feature = Feature.find_or_initialize_by(slug: "operational_log_indexing")
    feature.update!(category: "Operations", name: "Operational log indexing", enabled: true)
    Feature.clear_enabled_cache!("operational_log_indexing")
    OperationalLogging.reset_instance_configuration_cache!
    Observability::EventSink.clear!(kind: :operational)
    Factories.repository(user: user, owner: "tkadauke", name: "syrus")
    sign_in_as(user)
    terminal_session(user: user)

    get "/api/v1/app/terminal_sessions/open_count"
    Observability::EventSink.flush!(kinds: [ :operational ])

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("v" => ApiVersion::CURRENT, "count" => 1)
    events = OperationalLogEvent.where(source: "action_controller").select do |event|
      event.context["method"] == "GET" && event.context["path"] == "/api/v1/app/terminal_sessions/open_count"
    end
    expect(events.sole.context).to include(
      "controller" => "Api::V1::App::TerminalSessionsController",
      "action" => "open_count"
    )
  ensure
    Observability::EventSink.clear!(kind: :operational)
    OperationalLogging.reset_instance_configuration_cache!
    Current.reset
  end

  it "shows a session scoped to the current user" do
    sign_in_as(user)
    session = terminal_session(user: user, workflow: workflow)
    expect(session.auth_token).to match(/\A\h{64}\z/)

    get "/api/v1/app/terminal_sessions/#{session.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["session"]).to include("id" => session.id, "workflow_id" => workflow.id)
    expect(parse_body["session"]).not_to have_key("auth_token")
  end

  it "does not show another user's session" do
    sign_in_as(user)
    session = terminal_session(user: other_user, name: "Other", working_directory: "/tmp/other")

    get "/api/v1/app/terminal_sessions/#{session.id}"

    expect(response).to have_http_status(:not_found)
  end

  it "kills the current user's session" do
    sign_in_as(user)
    session = terminal_session(user: user)

    delete "/api/v1/app/terminal_sessions/#{session.id}", as: :json

    expect(response).to have_http_status(:ok)
    expect(session.reload.outcome).to eq("killed")
    expect(session.finished_at).to be_present
    expect(parse_body.dig("session", "outcome")).to eq("killed")
  end

  it "supports the legacy kill endpoint" do
    sign_in_as(user)
    session = terminal_session(user: user)

    post "/api/v1/app/terminal_sessions/#{session.id}/kill", as: :json

    expect(response).to have_http_status(:ok)
    expect(session.reload.outcome).to eq("killed")
    expect(parse_body.dig("session", "finished_at")).to be_present
  end

  it "does not kill another user's session" do
    sign_in_as(user)
    session = terminal_session(user: other_user, name: "Other", working_directory: "/tmp/other")

    delete "/api/v1/app/terminal_sessions/#{session.id}", as: :json

    expect(response).to have_http_status(:not_found)
    expect(session.reload.outcome).to be_nil
    expect(session.finished_at).to be_nil
  end
  describe "Terminal Actions" do
    let(:shell) { terminal_session }
    let(:focus) { { type: "terminal", id: shell.id.to_s, revision: Terminal::SessionActions.revision(shell) } }
    let(:request_body) { { account: user.id, provider: "terminal.sessions", route: "/terminal", selection: [], focus: } }

    before { sign_in_as(user) }

    it "discovers live commands for the owner and withholds expired or disabled targets" do
      post "/api/v1/app/actions/discover", params: request_body, as: :json
      expect(parse_body.fetch("rows").pluck("key")).to include(*%w[terminate rename split copy clear find])
      shell.update!(name: "Changed")
      post "/api/v1/app/actions/discover", params: request_body, as: :json
      expect(parse_body.fetch("rows").pluck("key")).not_to include("terminate", "rename")
      PluginRecord.find_by!(name: "terminal").update!(enabled: false)
      post "/api/v1/app/actions/discover", params: request_body, as: :json
      expect(response).to have_http_status(:conflict)
    end

    it "renames once, rejects stale termination, and only removes the selected ended session" do
      path = "/api/v1/app/terminal_sessions/#{shell.id}"
      guard = { account: user.id, revision: focus[:revision] }
      post "#{path}/rename", params: guard.merge(name: "  Local  "), as: :json
      expect(response).to have_http_status(:ok)
      expect(shell.reload.name).to eq("Local")
      post "#{path}/terminate", params: guard, as: :json
      expect(response).to have_http_status(:conflict)
      guard[:revision] = Terminal::SessionActions.revision(shell)
      post "#{path}/remove", params: guard, as: :json
      expect(response).to have_http_status(:conflict)
      expect(shell.reload).to be_running
      post "#{path}/terminate", params: guard, as: :json
      expect(shell.reload.outcome).to eq("killed")
      other = terminal_session(user: other_user, name: "Local", finished_at: Time.current)
      post "/api/v1/app/actions/lookup", params: request_body.merge(command: "remove", query: "Local"), as: :json
      rows = parse_body.fetch("rows")
      expect(rows.pluck("id")).to eq([ shell.id.to_s ])
      post "#{path}/remove", params: guard.merge(revision: rows.first.fetch("revision")), as: :json
      expect(Terminal::Session.exists?(shell.id)).to be(false)
      expect(other.reload).to be_finished
    end

    it "does not let a member create a shell or act on someone else's session" do
      Factories.user(admin: true)
      member = Factories.user(admin: false)
      sign_in_as(member)
      post "/api/v1/app/actions/discover", params: request_body.merge(account: member.id), as: :json
      expect(parse_body.fetch("rows")).to be_empty
      post "/api/v1/app/terminal_sessions/#{shell.id}/terminate", params: { account: member.id, revision: focus[:revision] }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(shell.reload).to be_running
    end
  end
end
