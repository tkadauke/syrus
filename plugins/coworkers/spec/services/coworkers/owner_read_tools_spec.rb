require "rails_helper"

RSpec.describe "owner-scoped coworker read tools" do
  let_it_be(:owner) { Factories.user }
  let_it_be(:chat) { ChatSession.create!(user: owner) }
  let(:context) { { chat_session: chat } }

  def create_coworker(name:, handle:, owner_user: owner, **attributes)
    Coworkers::Coworker.create!({
      owner_user: owner_user, name: name, handle: handle,
      workspace_repo: "https://github.com/acme/workspace.git"
    }.merge(attributes))
  end

  def payload(response)
    JSON.parse(response.content.first.fetch(:text))
  end

  it "lists only the current owner's coworkers in deterministic name/id order" do
    second = create_coworker(name: "zoe", handle: "zoe")
    first = create_coworker(name: "Ada", handle: "ada")
    same_name = create_coworker(name: "ada", handle: "ada-two")
    create_coworker(name: "Hidden", handle: "hidden-owner-read", owner_user: Factories.user)

    response = Coworkers::McpTools::ListCoworkersTool.call(server_context: context)

    expect(payload(response).fetch("coworkers").pluck("id")).to eq([ first.id, same_name.id, second.id ])
  end

  it "lists every catalog grant with each coworker's policy, scope, and tools" do
    coworker = create_coworker(name: "Maya", handle: "maya-grant-list")
    descriptor = Coworkers::GrantCatalog::Descriptor.new(
      name: "database.read", label: "Read database", description: "Read it", default_policy: "confirm", maximum_policy: "auto",
      tools: [ "list_database_tables" ], scope_options_callback: ->(user:) { [ user.id ] },
      scope_label_callback: ->(value) { "Connection #{value}" }, valid_scope_callback: ->(value, user:) { value == user.id }
    )
    allow(Coworkers::GrantCatalog).to receive(:all).and_return([ descriptor ])
    PermissionRule.create!(owner_user: owner, created_by_user: owner, updated_by_user: owner,
      subject_selector_type: "agent", subject_selector_id: coworker.id.to_s, subject_role_keys: [],
      capability: "database.read@v1", operation: "database.read/list_database_tables@v1",
      resource_type: "database", resource_scope: { "connection_id" => owner.id }, constraints: {},
      policy: "ask", policy_layer: "agent", source: "coworker_permission", provenance: {}, delegable: false)

    result = payload(Coworkers::McpTools::ListCoworkerGrantsTool.call(server_context: context)).fetch("coworkers").sole

    expect(result).to include("id" => coworker.id, "handle" => coworker.handle)
    expect(result.fetch("grants").sole).to include(
      "capability" => "database.read", "approval_policy" => "confirm", "scope" => owner.id,
      "scope_label" => "Connection #{owner.id}", "tools" => [ "list_database_tables" ]
    )
  end

  it "loads owner scope options once per listing as the coworker count grows" do
    repository = Factories.repository(user: owner)
    descriptor = Coworkers::GrantCatalog::Descriptor.new(
      name: "example.read", label: "Read", description: "Read", maximum_policy: "auto", tools: [],
      scope_options_callback: ->(user:) { Repository.accessible_to(user).ids },
      scope_label_callback: ->(value) { value.to_s }, valid_scope_callback: nil
    )
    allow(Coworkers::GrantCatalog).to receive(:all).and_return([ descriptor ])

    2.times do |index|
      create_coworker(name: "Agent #{index}", handle: "scope-agent-#{index}")
      queries = []
      capture = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/SELECT.*FROM .repositories./i) }
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        rows = payload(Coworkers::McpTools::ListCoworkerGrantsTool.call(server_context: context)).fetch("coworkers")
        expect(rows.size).to eq(index + 1)
        rows.each do |row|
          expect(row.fetch("grants").sole.fetch("scope_options")).to include(
            "value" => repository.id, "label" => repository.id.to_s
          )
        end
      end
      expect(queries.size).to eq(1)
    end
  end

  it "loads canonical rules once for the complete coworker list" do
    ids = []
    one, many = [ 1, 2 ].map do |additional|
      additional.times do
        coworker = create_coworker(name: "Agent #{ids.size}", handle: "agent-#{ids.size}")
        coworker.permission_rules.update!(capability: "syrus.read_jobs", approval_policy: "auto", actor: owner)
        ids << coworker.id
      end
      queries = []
      callback = lambda do |*, event|
        queries << event[:sql] if !event[:cached] && event[:sql].match?(/FROM ["`]permission_rules["`]/i)
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        response = Coworkers::McpTools::ListCoworkerGrantsTool.call(server_context: context)
        expect(payload(response).fetch("coworkers").pluck("id")).to match_array(ids)
      end
      queries.size
    end

    expect(many).to be <= one
  end

  it "filters by state and bounded text across name, handle, and role summary" do
    create_coworker(name: "Ada", handle: "ada-filter", role_summary: "Security researcher")
    paused = create_coworker(name: "Maya", handle: "maya-filter", role_summary: "QA lead", state: "paused")

    response = Coworkers::McpTools::ListCoworkersTool.call(server_context: context, state: "paused", query: "QA", limit: 500)
    expect(payload(response)).to include("limit" => 50)
    expect(payload(response).fetch("coworkers").pluck("id")).to eq([ paused.id ])

    oversized = Coworkers::McpTools::ListCoworkersTool.call(server_context: context, query: "x" * 201)
    expect(oversized).to be_error
  end

  it "reads by owner-scoped numeric ID or handle without exposing another owner's record" do
    coworker = create_coworker(name: "Maya", handle: "maya-read", chat_provider: "codex", role_summary: "QA engineer")
    hidden = create_coworker(name: "Hidden", handle: "hidden-read", owner_user: Factories.user)

    by_id = Coworkers::McpTools::ReadCoworkerTool.call(server_context: context, coworker_id: coworker.id)
    by_handle = Coworkers::McpTools::ReadCoworkerTool.call(server_context: context, handle: "@MAYA-READ")
    foreign = Coworkers::McpTools::ReadCoworkerTool.call(server_context: context, coworker_id: hidden.id)

    expect(payload(by_id).dig("coworker", "id")).to eq(coworker.id)
    expect(payload(by_handle).dig("coworker", "id")).to eq(coworker.id)
    expect(foreign).to be_error
    expect(foreign.content.first.fetch(:text)).to eq("Error: coworker not found")
  end

  it "returns a compact dedicated configuration shape with grants and chats but no credentials" do
    coworker = create_coworker(name: "Maya", handle: "maya-shape", chat_model: "gpt-example")
    coworker.update_column(:workspace_repo, "https://oauth-secret@github.com/acme/workspace.git")
    coworker.permission_rules.update!(capability: "workspace.files", approval_policy: "confirm", actor: owner,
      constraints: { "confirm_paths" => [ "SOUL.md" ] })
    main_chat = ChatSession.create!(user: owner, title: "Maya main")
    Coworkers::Chat.create!(coworker: coworker, chat_session: main_chat, role: "main")
    source_chat = ChatSession.create!(user: owner, title: "Source")
    mention_chat = ChatSession.create!(user: owner, title: "Maya mention", hidden_at: Time.current)
    Coworkers::Chat.create!(coworker: coworker, chat_session: mention_chat, source_chat_session: source_chat, role: "mention")

    result = payload(Coworkers::McpTools::ReadCoworkerTool.call(server_context: context, handle: "maya-shape")).fetch("coworker")

    expect(result.keys).to include(*%w[id name handle role_summary state appearance path main_chat model_configuration workspace grants chats active_schedules])
    expect(result.dig("model_configuration", "model")).to eq("value" => "gpt-example", "source" => "coworker")
    expect(result.dig("model_configuration", "effort", "source")).to eq("account_default")
    expect(result.dig("workspace", "home_branch")).to eq("coworkers/maya-shape")
    expect(result.dig("workspace", "repository")).to eq("https://github.com/acme/workspace.git")
    expect(result.fetch("grants").first).to include("approval_policy" => "confirm", "constraints" => { "confirm_paths" => [ "SOUL.md" ] })
    expect(result.fetch("chats")).to contain_exactly(include("role" => "main", "path" => "/chats/#{main_chat.id}"))
    expect(result.to_json).not_to match(/oauth-secret|token|credential|password|authenticated_remote/i)
  end

  it "omits an authenticated non-GitHub workspace remote" do
    coworker = create_coworker(name: "Legacy", handle: "legacy-remote")
    coworker.update_column(:workspace_repo, "https://api-user:super-secret@example.com/org/repo.git")

    result = payload(
      Coworkers::McpTools::ReadCoworkerTool.call(server_context: context, coworker_id: coworker.id)
    ).fetch("coworker")

    expect(result.dig("workspace", "repository")).to be_nil
    expect(result.to_json).not_to include("api-user", "super-secret", "example.com")
  end

  it "requires exactly one reference" do
    expect(Coworkers::McpTools::ReadCoworkerTool.call(server_context: context)).to be_error
    expect(Coworkers::McpTools::ReadCoworkerTool.call(server_context: context, coworker_id: 1, handle: "maya")).to be_error
  end
end
