require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/processes", type: :request do
  before { SmartFolder.ensure_spawned_process_builtins! }

  let_it_be(:admin) { Factories.user }
  let_it_be(:non_admin) do
    admin
    Factories.user
  end

  def parse_body
    JSON.parse(response.body)
  end

  def capture_sql
    queries = []
    callback = ->(_name, _started, _finished, _id, payload) do
      next if payload[:name] == "SCHEMA"

      queries << payload[:sql]
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  def fixture(**overrides)
    SpawnedProcess.create!({
      kind: "agent",
      command: "claude --print",
      hostname: "syrus-worker-test",
      started_at: 30.seconds.ago,
      last_chunk_at: 5.seconds.ago
    }.merge(overrides))
  end

  def design_doc_agent_process(requested_by_user:, title:)
    doc = DesignDocs::DesignDoc.create!(
      owner_user: requested_by_user,
      title: title,
      markdown: "Design notes",
      visibility: "private"
    )
    version = doc.versions.create!(markdown: doc.markdown, version_number: 1, actor_kind: "user", actor_user: requested_by_user)
    doc.update!(current_version: version)
    comment_result = DesignDocs::CreateComment.call(
      design_doc: doc,
      user: requested_by_user,
      attributes: { body: "Needs review", start_offset: 0, end_offset: 6, selected_markdown: "Design" }
    )
    run = DesignDocs::DesignDocAgentRun.create!(
      design_doc: doc,
      thread: comment_result.thread,
      triggering_comment: comment_result.comment,
      requested_by_user: requested_by_user,
      base_version: version,
      agent_provider: "codex",
      status: "succeeded",
      started_at: 1.minute.ago,
      finished_at: 30.seconds.ago
    )
    fixture(agent: Agent.find_or_create_for!(run), finished_at: 20.seconds.ago, outcome: "succeeded", exit_status: 0)
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/admin/processes"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "403s with a JSON error for non-admin users" do
    sign_in_as(non_admin)

    get "/api/v1/app/admin/processes"

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "defaults to the Running smart folder when no filter or folder is requested" do
    sign_in_as(admin)
    running = fixture
    fixture(started_at: 5.hours.ago, finished_at: 4.hours.ago, outcome: "succeeded", exit_status: 0)

    get "/api/v1/app/admin/processes"

    expect(response).to have_http_status(:ok)
    body = parse_body
    running_folder = SmartFolder.for_subject(:spawned_process).find_by!(name: "Running")
    expect(body["active_smart_folder_id"]).to eq(running_folder.id)
    expect(body["filter"]).to eq(Filters::SmartFolderResolution.preset_tree(running_folder.builtin_key))
    expect(body["processes"].map { |process| process["id"] }).to eq([ running.id ])
    expect(body["running_total"]).to eq(SpawnedProcess.running.count)
    expect(body.dig("controls", "filter_schema").map { |field| field["field"] }).to include(
      "state",
      "kind",
      "user_id",
      "hostname",
      "chat_session_id",
      "command",
      "workdir",
      "exit_status",
      "kill_requested_at",
      "kill_requested_by_user_id",
      "wall_timeout_s",
      "silent_timeout_s",
      "last_chunk_at"
    )
    user_field = body.dig("controls", "filter_schema").find { |field| field["field"] == "user_id" }
    expect(user_field).to include("bucket" => "fk", "typeahead" => true)
    hostname_field = body.dig("controls", "filter_schema").find { |field| field["field"] == "hostname" }
    expect(hostname_field).to include("typeahead" => true)
    expect(hostname_field).not_to have_key("values")
    expect(body["smart_folders"].find { |folder| folder["name"] == "Running" }).to include(
      "count" => 1,
      "active" => true,
      "path" => a_string_matching(%r{\A/admin/processes\?smart_folder_id=})
    )
  end

  it "reuses the built-in process count for the running total" do
    sign_in_as(admin)
    fixture
    # The All view keeps the pagination count separate from the Running folder.
    queries = capture_sql { get "/api/v1/app/admin/processes", params: { smart_folder_id: "" } }

    expect(response).to have_http_status(:ok)
    running = parse_body.fetch("smart_folders").find { |folder| folder["name"] == "Running" }
    expect(running.fetch("count")).to eq(1)
    expect(parse_body.fetch("running_total")).to eq(running.fetch("count"))
    counts = queries.grep(/SELECT COUNT.*FROM .*spawned_processes.*finished_at.*IS NULL/i)
    expect(counts.tally.select { |_, count| count > 1 }).to be_empty
  end

  it "shows the unfiltered active+recent view when the All folder is explicitly requested" do
    sign_in_as(admin)
    running = fixture
    fixture(started_at: 5.hours.ago, finished_at: 4.hours.ago, outcome: "succeeded", exit_status: 0)

    get "/api/v1/app/admin/processes", params: { smart_folder_id: "" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["active_smart_folder_id"]).to be_nil
    expect(body["processes"].map { |process| process["id"] }).to include(running.id)
    expect(body["filter"]).to eq("and" => [])
  end

  it "redacts GitHub credentials from process inventory commands" do
    sign_in_as(admin)
    fixture(command: "git clone https://x-access-token:ghp_adminsecret@github.com/acme/widgets.git")

    get "/api/v1/app/admin/processes"

    expect(response).to have_http_status(:ok)
    serialized = response.body
    expect(serialized).to include("https://x-access-token:[REDACTED]@github.com/acme/widgets.git")
    expect(serialized).not_to include("ghp_adminsecret")
    expect(serialized).not_to include("x-access-token:ghp_")
  end

  it "filters the process inventory" do
    sign_in_as(admin)
    fixture(kind: "agent")
    grader = fixture(kind: "grader", command: "bin/rspec")

    get "/api/v1/app/admin/processes", params: { kind: "grader", state: "running" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["processes"].map { |process| process["id"] }).to eq([ grader.id ])
    expect(body["filter"]).to eq(
      "and" => [
        { "field" => "state", "op" => "is", "value" => "running" },
        { "field" => "kind", "op" => "is", "value" => "grader" }
      ]
    )
  end

  it "filters and sorts by operational process fields" do
    sign_in_as(admin)
    chat = ChatSession.create!(user: admin, title: "Ops")
    matching = fixture(kind: "chat_prepare",
                       chat_session: chat,
                       command: "bundle exec rails runner",
                       workdir: "/srv/syrus",
                       finished_at: 1.minute.ago,
                       outcome: "failed",
                       exit_status: 17,
                       wall_timeout_s: 900,
                       silent_timeout_s: 120,
                       kill_requested_at: 30.seconds.ago,
                       kill_requested_by_user: admin)
    fixture(command: "npm test", workdir: "/tmp", finished_at: 1.minute.ago, outcome: "succeeded", exit_status: 0)
    tree = {
      "and" => [
        { "field" => "chat_session_id", "op" => "is", "value" => chat.id.to_s },
        { "field" => "command", "op" => "contains", "value" => "rails" },
        { "field" => "exit_status", "op" => "equals", "value" => 17 }
      ]
    }

    get "/api/v1/app/admin/processes", params: { q: Filters::QueryParam.encode(tree), sort: "exit_status", direction: "desc", smart_folder_id: "" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["processes"].map { |process| process["id"] }).to eq([ matching.id ])
    expect(body["processes"].first).to include(
      "chat_session_id" => chat.id,
      "workdir" => "/srv/syrus",
      "exit_status" => 17,
      "wall_timeout_s" => 900,
      "silent_timeout_s" => 120,
      "kill_requested_by_user_id" => admin.id
    )
    expect(body["sort"]).to eq("column" => "exit_status", "direction" => "desc")
  end

  it "applies spawned process smart folders" do
    sign_in_as(admin)
    SmartFolder.ensure_spawned_process_builtins!
    running = fixture
    fixture(started_at: 5.hours.ago, finished_at: 4.hours.ago, outcome: "succeeded", exit_status: 0)
    folder = SmartFolder.for_subject(:spawned_process).find_by!(name: "Running")

    get "/api/v1/app/admin/processes", params: { smart_folder_id: folder.id }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["active_smart_folder_id"]).to eq(folder.id)
    expect(body["processes"].map { |process| process["id"] }).to eq([ running.id ])
    expect(body["smart_folders"].find { |row| row["id"] == folder.id }).to include("active" => true, "count" => 1)
  end

  it "exposes a built-in folder as editable filter state and honors last-chip removal" do
    sign_in_as(admin)
    SmartFolder.ensure_spawned_process_builtins!
    folder = SmartFolder.for_subject(:spawned_process).find_by!(name: "Running")

    get "/api/v1/app/admin/processes", params: { smart_folder_id: folder.id }
    expect(parse_body["filter"]).to eq(Filters::SmartFolderResolution.preset_tree(folder.builtin_key))

    added = { "and" => [
      { "field" => "smart_folder_preset", "op" => "is", "value" => folder.builtin_key },
      { "field" => "kind", "op" => "is", "value" => "agent" }
    ] }
    edited = { "and" => [ { "field" => "kind", "op" => "is", "value" => "grader" } ] }
    contradictory = { "and" => [ { "field" => "state", "op" => "is", "value" => "finished" } ] }

    [ added, edited, contradictory ].each do |tree|
      get "/api/v1/app/admin/processes", params: { smart_folder_id: folder.id, q: Filters::QueryParam.encode(tree) }
      expect(parse_body["filter"]).to eq(tree)
    end

    get "/api/v1/app/admin/processes", params: {
      smart_folder_id: folder.id,
      q: Filters::QueryParam.encode("and" => [])
    }
    expect(parse_body["filter"]).to eq("and" => [])
  end

  it "treats an explicit empty q on the bare route as unfiltered instead of defaulting to Running" do
    sign_in_as(admin)
    SmartFolder.ensure_spawned_process_builtins!

    get "/api/v1/app/admin/processes", params: { q: Filters::QueryParam.encode("and" => []) }

    expect(parse_body).to include("active_smart_folder_id" => nil, "filter" => { "and" => [] })
  end

  it "returns the active user-defined process folder filter when no q is present" do
    sign_in_as(admin)
    running = fixture(kind: "agent")
    fixture(kind: "grader", started_at: 5.hours.ago, finished_at: 4.hours.ago, outcome: "succeeded", exit_status: 0)
    folder_tree = {
      "and" => [
        { "field" => "state", "op" => "is", "value" => "running" }
      ]
    }
    folder = admin.smart_folders.create!(
      name: "Running processes",
      kind: "user_defined",
      subject_type: "spawned_process",
      filter: folder_tree,
      position: 0
    )

    get "/api/v1/app/admin/processes", params: { smart_folder_id: folder.id }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["filter"]).to eq(folder_tree)
    expect(body["processes"].map { |process| process["id"] }).to eq([ running.id ])
  end

  it "returns only the URL process filter when a user-defined folder also has q" do
    sign_in_as(admin)
    fixture(kind: "agent")
    running_grader = fixture(kind: "grader", command: "bin/rspec")
    finished_grader = fixture(kind: "grader", command: "bin/rubocop", started_at: 5.hours.ago, finished_at: 4.hours.ago, outcome: "succeeded", exit_status: 0)
    folder_tree = {
      "and" => [
        { "field" => "state", "op" => "is", "value" => "running" }
      ]
    }
    url_tree = {
      "and" => [
        { "field" => "kind", "op" => "is", "value" => "grader" }
      ]
    }
    folder = admin.smart_folders.create!(
      name: "Running processes",
      kind: "user_defined",
      subject_type: "spawned_process",
      filter: folder_tree,
      position: 0
    )

    get "/api/v1/app/admin/processes", params: { smart_folder_id: folder.id, q: Filters::QueryParam.encode(url_tree) }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["filter"]).to eq(url_tree)
    expect(body["processes"].map { |process| process["id"] }).to contain_exactly(running_grader.id, finished_grader.id)
  end

  it "returns process detail with host metrics key" do
    sign_in_as(admin)
    job = Factories.job(user: admin)
    workflow = job.latest_workflow
    process = fixture(workflow: workflow)

    get "/api/v1/app/admin/processes/#{process.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "id" => process.id,
      "kind" => "agent",
      "workflow_id" => workflow.id,
      "workflow_slug" => "WF-#{workflow.id}",
      "workflow_path" => "/jobs/#{job.id}?tab=workflows#workflow-#{workflow.id}",
      "host_metrics" => nil
    )
  end

  it "attributes a workflow-run process to its Job as the owner" do
    sign_in_as(admin)
    job = Factories.job(user: admin)
    workflow = job.latest_workflow
    process = fixture(workflow: workflow)

    get "/api/v1/app/admin/processes/#{process.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["owner"]).to eq(
      "type" => "workflow",
      "label" => "JOB-#{job.id} · #{job.title}",
      "path" => "/jobs/#{job.id}?tab=workflows#workflow-#{workflow.id}"
    )
    expect(parse_body["user"]).to eq(
      "id" => admin.id,
      "label" => admin.display_name,
      "email_address" => admin.email_address,
      "path" => "/admin/users/#{admin.id}"
    )
  end

  it "attributes a chat-invocation process to its chat session as the owner" do
    sign_in_as(admin)
    chat_session = ChatSession.create!(user: admin, title: "Investigating flaky specs")
    process = fixture(kind: "chat_prepare", chat_session: chat_session)

    get "/api/v1/app/admin/processes/#{process.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["owner"]).to eq(
      "type" => "chat",
      "label" => "Investigating flaky specs",
      "path" => "/chats/#{chat_session.id}"
    )
    expect(parse_body["user"]).to include(
      "id" => admin.id,
      "email_address" => admin.email_address
    )
  end

  it "attributes a preview process to its Job via resource_attribution as the owner" do
    sign_in_as(admin)
    job = Factories.job(user: admin)
    process = fixture(kind: "preview", resource_attribution: { "job_id" => job.id, "port" => 3001 })

    get "/api/v1/app/admin/processes/#{process.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["owner"]).to eq(
      "type" => "preview",
      "label" => "Preview · JOB-#{job.id}",
      "path" => "/jobs/#{job.id}"
    )
    expect(parse_body["user"]).to include(
      "id" => admin.id,
      "email_address" => admin.email_address
    )
  end

  it "batches design-doc agent process owners on the index" do
    sign_in_as(admin)
    processes = [ design_doc_agent_process(requested_by_user: admin, title: "First") ]
    baseline = capture_sql { get "/api/v1/app/admin/processes", params: { smart_folder_id: "" } }
    expect(response).to have_http_status(:ok)
    3.times { |index| processes << design_doc_agent_process(requested_by_user: admin, title: "Design #{index}") }

    queries = capture_sql do
      get "/api/v1/app/admin/processes", params: { smart_folder_id: "" }
    end

    expect(response).to have_http_status(:ok)
    body = parse_body
    serialized = body.fetch("processes").select { |process| processes.map(&:id).include?(process.fetch("id")) }
    expect(serialized.pluck("id")).to match_array(processes.map(&:id))
    expect(serialized).to all(include("owner" => include("type" => "design_doc_agent_run"), "user" => include("id" => admin.id)))
    %w[design_doc_agent_runs design_docs].each do |table|
      pattern = /FROM ["`]?#{table}\b/i
      expect(queries.grep(pattern).size).to be <= baseline.grep(pattern).size
    end
  end

  it "reports no owner when a process carries no run/workflow/chat attribution" do
    sign_in_as(admin)
    process = fixture(kind: "deploy")

    get "/api/v1/app/admin/processes/#{process.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["owner"]).to be_nil
    expect(parse_body["user"]).to be_nil
  end

  it "stamps kill_requested_at" do
    sign_in_as(admin)
    process = fixture

    expect {
      post "/api/v1/app/admin/processes/#{process.id}/kill"
    }.to change { process.reload.kill_requested_at }.from(nil)

    expect(response).to have_http_status(:ok)
    expect(parse_body["kill_requested_at"]).to be_present
    expect(process.kill_requested_by_user).to eq(admin)
  end

  it "returns 409 if the process is already finished" do
    sign_in_as(admin)
    process = fixture(finished_at: Time.current, outcome: "succeeded", exit_status: 0)

    post "/api/v1/app/admin/processes/#{process.id}/kill"

    expect(response).to have_http_status(:conflict)
    expect(parse_body.dig("error", "code")).to eq("already_finished")
  end


  it "does not write smart-folder builtins while serving the index" do
    sign_in_as(admin)
    queries = capture_sql { get "/api/v1/app/admin/processes", params: { smart_folder_id: "" } }

    expect(queries.grep(/(?:INSERT INTO|UPDATE|DELETE FROM) .*smart_folders/i)).to be_empty
    expect(response).to have_http_status(:ok)
  end

  it "returns not modified when the process inventory etag matches" do
    sign_in_as(admin)
    fixture
    get "/api/v1/app/admin/processes", params: { smart_folder_id: "" }
    etag = response.headers.fetch("ETag")

    get "/api/v1/app/admin/processes", params: { smart_folder_id: "" }, headers: { "If-None-Match" => etag }

    expect(response).to have_http_status(:not_modified)
    expect(response.body).to be_empty
  end
end
