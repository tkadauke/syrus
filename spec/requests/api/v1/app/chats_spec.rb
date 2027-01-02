require "rails_helper"
require "tmpdir"

RSpec.describe "API: /api/v1/app/chats", :ci_only, type: :request do
  let(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  def parse_body
    JSON.parse(response.body)
  end

  def capture_sql
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      next if payload[:cached] || payload[:name] == "SCHEMA"

      queries << payload[:sql]
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  def expect_batched_reads(baseline, expanded, tables)
    tables.each do |table|
      reads = /\bFROM ["`]?#{table}["`]?\b/i
      expect(expanded.grep(reads).size).to be <= baseline.grep(reads).size,
        "loading more records increased reads from #{table}: #{expanded.grep(reads).join("\n")}"
    end
  end

  def create_chat_turn_retry(user:, scheduled_at: 5.minutes.from_now)
    chat = ChatSession.create!(
      user: user,
      last_message_at: 2.minutes.ago,
      turn_in_flight: true
    )
    message = chat.messages.create!(
      role: "user",
      content: { "text" => "Please retry this turn." },
      sender_user_id: user.id,
      created_at: 2.minutes.ago
    )
    chat.begin_turn_for!(message)
    attempt = ChatTurnAutoRetryAttempt.create!(
      chat_session: chat,
      root_user_message: message,
      user_message: message,
      attempt_number: 1,
      scheduled_at: scheduled_at
    )

    [ chat, message, attempt ]
  end

  it "401s with a JSON error when signed out" do
    get "/api/v1/app/chats"

    expect(response).to have_http_status(:unauthorized)
    expect(parse_body.dig("error", "code")).to eq("unauthorized")
  end

  it "accepts bearer-token authentication for CLI app API access" do
    user.update!(api_token: "cli-token")
    repository

    get "/api/v1/app/chats", headers: { "Authorization" => "Bearer cli-token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body).to have_key("groups")
    expect(parse_body).not_to have_key("repositories")

    get "/api/v1/app/chats/new", headers: { "Authorization" => "Bearer cli-token" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["repositories"]).to contain_exactly(include("id" => repository.id, "slug" => "acme/widgets"))
  end

  it "conditionally serves the chat payload from its entity and latest-message revision" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    chat.messages.create!(role: "user", content: { "text" => "Hello" }, sender_user: user)

    get "/api/v1/app/chats/#{chat.id}"
    etag = response.headers.fetch("ETag")

    get "/api/v1/app/chats/#{chat.id}", headers: { "If-None-Match" => etag }

    expect(response).to have_http_status(:not_modified)

    chat.messages.create!(role: "assistant", content: { "text" => "Hello back" })
    get "/api/v1/app/chats/#{chat.id}", headers: { "If-None-Match" => etag }

    expect(response).to have_http_status(:ok)
    expect(response.headers.fetch("ETag")).not_to eq(etag)
  end

  it "invalidates the chat payload ETag when callback-free turn state changes" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)

    get "/api/v1/app/chats/#{chat.id}"
    etag = response.headers.fetch("ETag")
    chat.update_columns(turn_in_flight: true)

    get "/api/v1/app/chats/#{chat.id}", headers: { "If-None-Match" => etag }

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("chat", "turn_in_flight")).to eq(true)
    expect(response.headers.fetch("ETag")).not_to eq(etag)
  end

  it "conditionally serves older message pages" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    messages = 3.times.map { |index| chat.messages.create!(role: "user", content: { "text" => "Message #{index}" }, sender_user: user) }

    get "/api/v1/app/chats/#{chat.id}/messages", params: { before: messages.last.id }
    etag = response.headers.fetch("ETag")
    get "/api/v1/app/chats/#{chat.id}/messages", params: { before: messages.last.id }, headers: { "If-None-Match" => etag }

    expect(response).to have_http_status(:not_modified)
  end

  it "scopes run invocation-context CLI access to the current repository and no chats" do
    prepare_search_tables
    job = Factories.job_with_run(repository: repository, run_attrs: { state: "running" })
    other_repository = Factories.repository(user: user, owner: "acme", name: "private")
    other_chat = ChatSession.create!(user: user, repository: other_repository, title: "Unrelated chat")
    create_indexed_message(other_chat, text: "needle private")
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)
    headers = { "Authorization" => "Bearer #{token}" }

    get "/api/v1/app/chats", headers: headers

    expect(response).to have_http_status(:ok)
    expect(parse_body.to_s).not_to include("Unrelated chat", "acme/private")

    get "/api/v1/app/chats/new", headers: headers

    expect(response).to have_http_status(:ok)
    expect(parse_body["repositories"]).to contain_exactly(include("id" => repository.id, "slug" => "acme/widgets"))
    expect(parse_body.to_s).not_to include("acme/private")

    get "/api/v1/app/chats/search", params: { q: "needle" }, headers: headers

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("results" => [], "total" => 0)
  end

  it "scopes chat invocation-context CLI access to the current chat and attached repositories" do
    prepare_search_tables
    current_chat = ChatSession.create!(user: user, repository: repository, title: "Current chat")
    other_repository = Factories.repository(user: user, owner: "acme", name: "private")
    other_chat = ChatSession.create!(user: user, repository: other_repository, title: "Unrelated chat")
    current_message = create_indexed_message(current_chat, text: "needle current", role: "user")
    create_indexed_message(other_chat, text: "needle private")
    token = McpInvocationContext.issue_for_app_chat(current_chat, current_message: current_message, expires_in: 5.minutes)
    headers = { "Authorization" => "Bearer #{token}" }

    get "/api/v1/app/chats", headers: headers

    expect(response).to have_http_status(:ok)
    expect(parse_body.to_s).to include("Current chat")
    expect(parse_body.to_s).not_to include("Unrelated chat", "acme/private")

    get "/api/v1/app/chats/new", headers: headers

    expect(response).to have_http_status(:ok)
    expect(parse_body["repositories"]).to contain_exactly(include("id" => repository.id, "slug" => "acme/widgets"))
    expect(parse_body.to_s).not_to include("acme/private")

    get "/api/v1/app/chats/search", params: { q: "needle" }, headers: headers

    expect(response).to have_http_status(:ok)
    expect(parse_body["total"]).to eq(1)
    expect(parse_body["results"]).to contain_exactly(include("chat_session_id" => current_chat.id))
    expect(parse_body.to_s).not_to include("Unrelated chat")
  end

  describe "GET /api/v1/app/chats/new" do
    it "returns the repository from the most recently created chat session with one attached" do
      sign_in_as(user)
      older_repo = Factories.repository(user: user, owner: "acme", name: "aardvark")
      newer_repo = Factories.repository(user: user, owner: "acme", name: "zebra")

      older_chat = ChatSession.create!(user: user, repository: older_repo)
      older_chat.update_columns(created_at: 2.hours.ago)
      ChatSession.create!(user: user, repository: newer_repo)

      get "/api/v1/app/chats/new"

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include(
        "default_repository_id" => newer_repo.id,
        "repositories" => [
          include("id" => older_repo.id, "slug" => "acme/aardvark"),
          include("id" => newer_repo.id, "slug" => "acme/zebra")
        ],
        "effective_chat_provider" => "claude",
        "effective_chat_provider_label" => "Claude",
        "chat_provider_options" => include(include("value" => "claude", "label" => "Claude", "configured" => true))
      )
    end

    it "composes repository filters before selecting the most recent repository" do
      sign_in_as(user)
      older_repo = Factories.repository(user: user, owner: "acme", name: "ordinary")
      first_excluded_repo = Factories.repository(user: user, owner: "acme", name: "first-excluded")
      second_excluded_repo = Factories.repository(user: user, owner: "acme", name: "second-excluded")
      ChatSession.create!(user: user, repository: older_repo)
      ChatSession.create!(user: user, repository: first_excluded_repo)
      ChatSession.create!(user: user, repository: second_excluded_repo)
      first_filter = Class.new
      first_filter.define_singleton_method(:apply) { |scope:, user:| scope.where.not(id: first_excluded_repo.id) }
      second_filter = Class.new
      second_filter.define_singleton_method(:apply) { |scope:, user:| scope.where.not(id: second_excluded_repo.id) }
      allow(Syrus::Plugin::Policy).to receive(:restrictions).and_call_original
      allow(Syrus::Plugin::Policy).to receive(:restrictions).with(:repository_filters).and_return([ first_filter, second_filter ])

      get "/api/v1/app/chats/new"

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("default_repository_id" => older_repo.id)
      expect(parse_body["repositories"]).to include(
        include("id" => first_excluded_repo.id),
        include("id" => second_excluded_repo.id)
      )
    end

    it "includes repositories available through membership" do
      sign_in_as(user)
      member_repo = Factories.repository(user: Factories.user, owner: "member", name: "widgets")
      RepositoryMembership.create!(repository: member_repo, user: user, role: "write")

      get "/api/v1/app/chats/new"

      expect(response).to have_http_status(:ok)
      expect(parse_body["repositories"]).to include(include("id" => member_repo.id, "slug" => "member/widgets"))
    end

    it "falls back to alphabetical-first active repository when no chat session has a repository" do
      sign_in_as(user)
      ChatSession.create!(user: user)
      repo_a = Factories.repository(user: user, owner: "acme", name: "aardvark")
      Factories.repository(user: user, owner: "acme", name: "zebra")

      get "/api/v1/app/chats/new"

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("default_repository_id" => repo_a.id)
    end

    it "returns nil when the user has no repositories" do
      sign_in_as(user)

      get "/api/v1/app/chats/new"

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("default_repository_id" => nil)
    end

    it "returns configured provider metadata for new chat creation" do
      sign_in_as(user)
      user.update!(chat_provider: "codex", codex_api_key: "sk-test")

      get "/api/v1/app/chats/new"

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include(
        "effective_chat_provider" => "codex",
        "effective_chat_provider_label" => "Codex"
      )
      expect(parse_body["chat_provider_options"]).to include(
        include("value" => "claude", "label" => "Claude", "configured" => true),
        include("value" => "codex", "label" => "Codex", "configured" => true)
      )
    end

    it "supports conditional requests for unchanged picker data" do
      sign_in_as(user)
      repository

      get "/api/v1/app/chats/new"
      etag = response.headers.fetch("ETag")
      expect(response.headers.fetch("Cache-Control")).to include("private", "max-age=30")

      get "/api/v1/app/chats/new", headers: { "If-None-Match" => etag }

      expect(response).to have_http_status(:not_modified)
      expect(response.body).to be_empty
    end
  end

  describe "GET /api/v1/app/chats/:id/preview" do
    it "returns a slim preview payload with title, participants, and pending-work counts" do
      sign_in_as(user)
      other_user = Factories.user(claude_oauth_token: "oat-other")
      chat = ChatSession.create!(user: user, title: "Launch planning", conversation_kind: "group")
      chat.chat_participants.create!(user: other_user, role: "member")
      job = Factories.job(repository: repository)
      ChatProposal.create!(chat_session: chat, slug: "auth-map", title: "Map auth", body: "Trace auth.")
      chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => job.id })

      get "/api/v1/app/chats/#{chat.id}/preview"

      expect(response).to have_http_status(:ok)
      expect(parse_body).to eq(
        "v" => 1,
        "id" => chat.id,
        "chat_slug" => "CHAT-#{chat.id}",
        "title" => "Launch planning",
        "title_pending" => false,
        "participants" => [
          { "id" => user.id, "name" => user.display_name, "avatar_url" => user.avatar_url, "role" => "owner" },
          { "id" => other_user.id, "name" => other_user.display_name, "avatar_url" => other_user.avatar_url, "role" => "member" }
        ],
        "pending_proposal_count" => 1,
        "pending_actions_count" => 1
      )
      etag = response.headers.fetch("ETag")
      expect(response.headers.fetch("Cache-Control")).to include("private", "max-age=30")

      get "/api/v1/app/chats/#{chat.id}/preview", headers: { "If-None-Match" => etag }
      expect(response).to have_http_status(:not_modified)
    end

    it "404s for a chat the current user does not participate in" do
      other_user = Factories.user(claude_oauth_token: "oat-other")
      other_chat = ChatSession.create!(user: other_user)
      sign_in_as(user)

      get "/api/v1/app/chats/#{other_chat.id}/preview"

      expect(response).to have_http_status(:not_found)
    end

    it "404s when the chat is soft-deleted" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      chat.soft_delete_by!(user)

      get "/api/v1/app/chats/#{chat.id}/preview"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "sharing" do
    let(:chat_session) { ChatSession.create!(user: user, title: "Launch planning") }

    it "generates a stable share token and returns the shared URL" do
      sign_in_as(user)

      post "/api/v1/app/chats/#{chat_session.id}/share"

      expect(response).to have_http_status(:ok)
      first_token = chat_session.reload.share_token
      expect(first_token).to be_present
      expect(parse_body["share_url"]).to eq(shared_chat_url(token: first_token))

      post "/api/v1/app/chats/#{chat_session.id}/share"

      expect(response).to have_http_status(:ok)
      expect(chat_session.reload.share_token).to eq(first_token)
      expect(parse_body["share_url"]).to eq(shared_chat_url(token: first_token))
    end

    it "does not let another user create a share link for an owned chat" do
      sign_in_as(Factories.user)

      post "/api/v1/app/chats/#{chat_session.id}/share"

      expect(response).to have_http_status(:not_found)
      expect(chat_session.reload.share_token).to be_nil
    end

    it "lets another authenticated user read the shared message payload" do
      chat_session.update!(share_token: SecureRandom.uuid)
      chat_session.messages.create!(role: "user", content: { "text" => "Can you review the rollout?" })
      chat_session.messages.create!(role: "assistant", content: { "text" => "The rollout needs a staged deploy." })
      sign_in_as(Factories.user)

      get "/api/v1/app/shared_chats/#{chat_session.share_token}"

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["chat"]).to include("id" => chat_session.id, "title" => "Launch planning")
      expect(body["messages"].map { |message| message["text"] }).to eq([
        "Can you review the rollout?",
        "The rollout needs a staged deploy."
      ])
      expect(body).not_to have_key("pending_actions")
      expect(body).not_to have_key("queued_messages")
      expect(body).not_to have_key("agent_questions")
    end

    it "serializes shared preview panels without per-panel version queries" do
      chat_session.update!(share_token: SecureRandom.uuid)
      viewer = Factories.user
      sign_in_as(viewer)
      version_reads = lambda do
        capture_sql do
          get "/api/v1/app/shared_chats/#{chat_session.share_token}"
          expect(response).to have_http_status(:ok)
        end.grep(/FROM .preview_panel_versions./i).size
      end

      PreviewPanel::Service.open!(chat_session: chat_session, title: "Mock 0", files: { "index.html" => "<p>0</p>" })
      baseline = version_reads.call
      1.upto(3) { |i| PreviewPanel::Service.open!(chat_session: chat_session, title: "Mock #{i}", files: { "index.html" => "<p>#{i}</p>" }) }

      expect(version_reads.call).to be <= baseline
      expect(parse_body["preview_panels"].pluck("title")).to contain_exactly("Mock 0", "Mock 1", "Mock 2", "Mock 3")
    end

    it "paginates shared history, omits tool results, and supports conditional caching" do
      chat_session.update!(share_token: SecureRandom.uuid)
      3.times { |index| chat_session.messages.create!(role: "user", content: { "text" => "Message #{index}" }) }
      chat_session.messages.create!(role: "tool_result", content: { "text" => "private tool output" })
      sign_in_as(Factories.user)

      get "/api/v1/app/shared_chats/#{chat_session.share_token}", params: { limit: 2 }

      expect(response).to have_http_status(:ok)
      expect(response.headers.fetch("Cache-Control")).to include("public")
      expect(parse_body.fetch("messages").pluck("text")).to eq([ "Message 1", "Message 2" ])
      expect(parse_body).to include("has_more_older" => true, "before_id" => chat_session.messages.find_by!(role: "user", content: { "text" => "Message 1" }).id)
      etag = response.headers.fetch("ETag")

      get "/api/v1/app/shared_chats/#{chat_session.share_token}", params: { limit: 2 }, headers: { "If-None-Match" => etag }
      expect(response).to have_http_status(:not_modified)

      chat_session.messages.find_by!(role: "user", content: { "text" => "Message 2" }).update!(content: { "text" => "Edited message" })
      get "/api/v1/app/shared_chats/#{chat_session.share_token}", params: { limit: 2 }, headers: { "If-None-Match" => etag }
      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("messages").pluck("text")).to include("Edited message")
    end

    it "serves shared stored attachments by URL" do
      chat_session.update!(share_token: SecureRandom.uuid)
      stored = chat_session.chat_file_attachments.build(name: "notes.txt", mime_type: "text/plain", byte_size: 5, checksum: "pending")
      stored.file.attach(io: StringIO.new("hello"), filename: "notes.txt", content_type: "text/plain")
      stored.save!
      message = chat_session.messages.create!(role: "user", content: {
        "text" => "Stored", "attachments" => [ { "id" => stored.id } ]
      })
      sign_in_as(Factories.user)

      get "/api/v1/app/shared_chats/#{chat_session.share_token}"

      attachment = parse_body.dig("messages", 0, "attachments", 0)
      expect(attachment).not_to have_key("data")
      expect(parse_body.dig("messages", 0, "content")).to eq({})
      get attachment.fetch("url")
      expect(response.body).to eq("hello")
      expect(response.headers["Cache-Control"]).to include("immutable")
      expect(message.reload.content.dig("attachments", 0)).to eq("id" => stored.id)
    end

    it "requires authentication to read a shared chat" do
      chat_session.update!(share_token: SecureRandom.uuid)

      get "/api/v1/app/shared_chats/#{chat_session.share_token}"

      expect(response).to have_http_status(:unauthorized)
    end

    it "404s for unknown shared chat tokens" do
      sign_in_as(user)

      get "/api/v1/app/shared_chats/unknown-token"

      expect(response).to have_http_status(:not_found)
    end
  end

  it "branches a chat with copied messages, the same owner, provider setting, and a derived name" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Release planning", chat_provider: "claude", last_message_at: 1.hour.ago)
    chat.messages.create!(role: "user", content: { "text" => "Plan the launch." }, created_at: 2.hours.ago)
    chat.messages.create!(role: "assistant", content: { "text" => "Draft milestones." }, created_at: 90.minutes.ago)

    expect {
      post "/api/v1/app/chats/#{chat.id}/branch"
    }.to change(ChatSession, :count).by(1)
      .and change(ChatMessage, :count).by(2)

    expect(response).to have_http_status(:created)
    branched = ChatSession.find(parse_body["id"])
    expect(parse_body["app_path"]).to eq(chat_path(branched))
    expect(branched.user).to eq(user)
    expect(branched.repository).to eq(repository)
    expect(branched.title).to eq("Release planning (branch)")
    expect(branched.chat_provider).to eq("claude")
    expect(branched.messages.count).to eq(chat.messages.count)
    expect(branched.messages.order(:created_at, :id).pluck(:role)).to eq(%w[user assistant])
    expect(branched.messages.order(:created_at, :id).map { |message| message.content["text"] })
      .to eq([ "Plan the launch.", "Draft milestones." ])
  end

  it "does not copy soft-deleted messages when branching a chat" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Cleared planning")
    deleted_message = chat.messages.create!(role: "user", content: { "text" => "Discard this history." })
    deleted_message.update!(deleted_at: Time.current, deleted_by_user: user)

    expect {
      post "/api/v1/app/chats/#{chat.id}/branch"
    }.to change(ChatSession, :count).by(1)
      .and change(ChatMessage, :count).by(0)

    expect(response).to have_http_status(:created)
    expect(ChatSession.find(parse_body["id"]).messages).to be_empty
  end

  it "preserves a default provider setting when branching an empty chat" do
    sign_in_as(user)
    user.update!(chat_provider: "codex")
    chat = ChatSession.create!(user: user, repository: repository, title: "Release planning", chat_provider: nil)

    post "/api/v1/app/chats/#{chat.id}/branch"

    expect(response).to have_http_status(:created)
    expect(ChatSession.find(parse_body["id"]).chat_provider).to eq("codex")
  end

  it "preserves the source provider when branching a chat with messages" do
    sign_in_as(user)
    user.update!(chat_provider: "claude")
    chat = ChatSession.create!(user: user, repository: repository, title: "Release planning", chat_provider: nil)
    chat.messages.create!(role: "user", content: { "text" => "Plan the launch." })

    post "/api/v1/app/chats/#{chat.id}/branch"

    expect(response).to have_http_status(:created)
    expect(ChatSession.find(parse_body["id"]).chat_provider).to eq("claude")
  end

  it "clamps a branched chat's derived title at the title length limit" do
    sign_in_as(user)
    max_title = "R" * ChatSession::TITLE_MAX_LENGTH
    chat = ChatSession.create!(user: user, repository: repository, title: max_title)

    post "/api/v1/app/chats/#{chat.id}/branch"

    expect(response).to have_http_status(:created)
    branched = ChatSession.find(parse_body["id"])
    expect(branched.title.length).to be <= ChatSession::TITLE_MAX_LENGTH
    expect(branched.title).to end_with(" (branch)")
    expect(branched.title).to start_with("RRRR")
  end

  it "rejects branching another user's chat" do
    sign_in_as(user)
    other_user = Factories.user
    other_repository = Factories.repository(user: other_user, owner: "other", name: "repo")
    other_chat = ChatSession.create!(user: other_user, repository: other_repository, title: "Private")
    other_chat.messages.create!(role: "user", content: { "text" => "Private context." })

    expect {
      post "/api/v1/app/chats/#{other_chat.id}/branch"
    }.not_to change(ChatSession, :count)

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "lists slim recent chat groups without repeating the new-chat repository picker" do
    sign_in_as(user)
    repository
    other_repo = Factories.repository(user: user, owner: "acme", name: "api")
    read_at = 3.hours.ago
    current_chat = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Planning open source release",
      last_message_at: 2.hours.ago,
      last_read_at: read_at
    )
    older_chat = ChatSession.create!(
      user: user,
      repository: other_repo,
      title: "Auth refactor discussion",
      last_message_at: 1.day.ago,
      last_read_at: Time.current
    )
    current_chat.update_columns(created_at: 3.hours.ago, updated_at: current_chat.last_message_at)
    older_chat.update_columns(created_at: 2.days.ago, updated_at: older_chat.last_message_at)
    ChatSession.create!(user: Factories.user, title: "Foreign chat", last_message_at: Time.current)
    ChatProposal.create!(chat_session: current_chat, slug: "auth-map", title: "Map auth", body: "Trace auth.")
    ChatProposal.create!(chat_session: current_chat, slug: "auth-done", title: "Done auth", body: "Already handled.", state: "confirmed")
    ChatProposal.create!(chat_session: older_chat, slug: "api-map", title: "Map API", body: "Trace API.")

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body).not_to have_key("repositories")
    expect(body["groups"].map { |group| group["key"] }).to eq([ "repository-#{repository.id}", "repository-#{other_repo.id}" ])
    expect(body["groups"].first).to include(
      "key" => "repository-#{repository.id}",
      "label" => "acme/widgets",
      "repository_id" => repository.id,
      "has_more" => false
    )
    expect(body["groups"].first["chats"].map { |chat| chat["id"] }).to eq([ current_chat.id ])
    expect(body["groups"].first["chats"].first).to include(
      "title" => "Planning open source release",
      "repository" => include("id" => repository.id, "slug" => "acme/widgets"),
      "unread" => true,
      "pending_proposal_count" => 1
    )
    expect(body["groups"].second["chats"].first).to include("id" => older_chat.id, "unread" => false, "pending_proposal_count" => 1)
    expect(body["groups"].first["chats"].first["last_message_at"]).to be_present
    expect(body.to_s).not_to include("Foreign chat")
  end

  it "uses the slim chat nav serializer without per-row provider settings" do
    sign_in_as(user)
    first = ChatSession.create!(user: user, repository: repository, title: "Fast sidebar", last_message_at: Time.current)
    ChatSession.create!(user: user, repository: repository, title: "Another sidebar chat", last_message_at: 1.minute.ago)
    goal = ChatGoal.create!(chat_session: first, user: user, repository: repository, prompt: "Do not repeat this in navigation")

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    rows = parse_body.fetch("groups").flat_map { |group| group.fetch("chats") }
    chat = rows.find { |candidate| candidate.fetch("id") == first.id }
    expect(chat).to include(
      "title" => "Fast sidebar",
      "effective_chat_provider" => "claude",
      "pending_proposal_count" => 0,
      "scratchpad_items_count" => 0
    )
    rows.each do |row|
      expect(row).not_to have_key("available_chat_models")
      expect(row).not_to have_key("chat_provider_options")
      expect(row).not_to have_key("provider_availability")
    end
    expect(chat.fetch("active_goal")).to eq("id" => goal.id, "status" => "active")
  end

  it "omits hidden chats from recent chat groups" do
    sign_in_as(user)
    visible_chat = ChatSession.create!(user: user, repository: repository, title: "Visible chat", last_message_at: 1.hour.ago)
    hidden_chat = ChatSession.create!(user: user, repository: repository, title: "Hidden chat", last_message_at: Time.current, hidden_at: 5.minutes.ago)

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    expect(response.headers.fetch("Cache-Control")).to include("private", "max-age=30")
    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |chat| chat["id"] }).to eq([ visible_chat.id ])
    expect(parse_body.to_s).not_to include(hidden_chat.title)
  end

  it "filters recent chat groups to unread chats while retaining the active read chat" do
    sign_in_as(user)
    unread_chat = ChatSession.create!(user: user, repository: repository, title: "Unread chat", last_message_at: Time.current, last_read_at: 1.hour.ago)
    active_read_chat = ChatSession.create!(user: user, repository: repository, title: "Open read chat", last_message_at: 2.hours.ago, last_read_at: 1.hour.ago)
    other_read_chat = ChatSession.create!(user: user, repository: repository, title: "Other read chat", last_message_at: 3.hours.ago, last_read_at: 1.hour.ago)

    get "/api/v1/app/chats", params: { unread_only: "1", active_chat_id: active_read_chat.id }

    expect(response).to have_http_status(:ok)
    chat_ids = parse_body["groups"].flat_map { |group| group["chats"].map { |chat| chat["id"] } }
    expect(chat_ids).to contain_exactly(unread_chat.id, active_read_chat.id)
    expect(chat_ids).not_to include(other_read_chat.id)
  end

  it "includes every repository chat group instead of only the global top twenty" do
    sign_in_as(user)
    old_repo = Factories.repository(user: user, owner: "acme", name: "old")

    20.times do |index|
      repo = Factories.repository(user: user, owner: "acme", name: "repo-#{index}")
      ChatSession.create!(user: user, repository: repo, title: "Recent #{index}", last_message_at: (index + 1).minutes.ago)
    end
    old_chat = ChatSession.create!(user: user, repository: old_repo, title: "Older repository chat", last_message_at: 2.days.ago)

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    expect(response.headers.fetch("Cache-Control")).to include("private", "max-age=30")
    body = parse_body
    expect(body["groups_has_more"]).to be(true)

    old_group = nil
    offset = 0
    while old_group.nil? && offset
      get "/api/v1/app/chats", params: { group_offset: offset.to_s }
      expect(response).to have_http_status(:ok)
      page = parse_body
      old_group = page["groups"].find { |group| group["repository_id"] == old_repo.id }
      offset = page["groups_next_offset"]
    end

    expect(old_group).to include("key" => "repository-#{old_repo.id}", "label" => "acme/old")
    expect(old_group["chats"].map { |chat| chat["id"] }).to eq([ old_chat.id ])
  end

  it "paginates date groups in the sidebar index" do
    sign_in_as(user)
    chats = 26.times.map do |index|
      timestamp = index.days.ago
      chat = ChatSession.create!(
        user: user,
        title: "Dated chat #{index}",
        last_message_at: timestamp
      )
      chat.update_columns(created_at: timestamp, updated_at: timestamp)
      chat
    end

    get "/api/v1/app/chats", params: { group_by: "date" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["groups"].size).to eq(8)
    expect(body["groups_has_more"]).to eq(true)
    expect(body["groups_next_offset"]).to eq(8)
    expect(body["groups"].first["chats"].map { |chat| chat["id"] }).to eq([ chats.first.id ])
    expect(body["groups"].last["chats"].map { |chat| chat["id"] }).to eq([ chats[7].id ])

    get "/api/v1/app/chats", params: { group_by: "date", group_offset: "8" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["groups"].size).to eq(8)
    expect(body["groups_has_more"]).to eq(true)
    expect(body["groups_next_offset"]).to eq(16)
    expect(body["groups"].flat_map { |group| group["chats"].map { |chat| chat["id"] } }).to eq(chats.slice(8, 8).map(&:id))
  end

  it "groups and labels chat dates in the current user's timezone" do
    user.update!(time_zone: "America/Los_Angeles")
    sign_in_as(user)
    travel_to Time.utc(2026, 1, 2, 8, 30) do
      yesterday = ChatSession.create!(user: user, title: "West coast yesterday", last_message_at: Time.utc(2026, 1, 2, 7, 45))
      today = ChatSession.create!(user: user, title: "West coast today", last_message_at: Time.utc(2026, 1, 2, 8, 15))

      get "/api/v1/app/chats", params: { group_by: "date" }

      groups = parse_body.fetch("groups")
      expect(groups.find { |group| group["label"] == "Today" }.fetch("chats").map { |chat| chat["id"] }).to include(today.id)
      expect(groups.find { |group| group["label"] == "Yesterday" }.fetch("chats").map { |chat| chat["id"] }).to include(yesterday.id)
    end
  end

  it "honors the configured size for initial chat groups" do
    sign_in_as(user)
    user.update!(recent_chats_group_size: 10)
    chats = 11.times.map do |index|
      ChatSession.create!(user: user, title: "Chat #{index}", last_message_at: index.minutes.ago)
    end

    get "/api/v1/app/chats"

    group = parse_body.fetch("groups").find { |item| item.fetch("key") == "general" }
    expect(group.fetch("chats").map { |chat| chat.fetch("id") }).to eq(chats.first(10).map(&:id))
    expect(group.fetch("has_more")).to eq(true)
  end

  it "loads initial sidebar chat groups without one chat query per repository" do
    sign_in_as(user)
    ChatSession.create!(user: user, title: "General chat", last_message_at: Time.current)
    load_groups = lambda do
      capture_sql do
        get "/api/v1/app/chats"
        expect(response).to have_http_status(:ok)
      end
    end

    baseline = nil
    8.times do |index|
      repo = Factories.repository(user: user, owner: "acme", name: "repo-#{index}")
      ChatSession.create!(user: user, repository: repo, title: "Repo chat #{index}", last_message_at: (index + 1).minutes.ago)
      baseline = load_groups.call if index == 1
    end
    queries = load_groups.call

    expect(parse_body["groups"].size).to eq(8)
    expect_batched_reads(baseline, queries, %w[chat_sessions repositories chat_messages workflows])
  end

  it "groups plugin chats in one batched lookup without exposing inaccessible or shared chats" do
    sign_in_as(user)
    user.update!(recent_chats_group_size: 5)
    newest = ChatSession.create!(user: user, title: "Newest agent", last_message_at: 1.minute.ago)
    older = ChatSession.create!(user: user, title: "Older agent", last_message_at: 2.minutes.ago)
    ordinary = ChatSession.create!(user: user, title: "Ordinary", last_message_at: 3.minutes.ago)
    other_user = Factories.user
    inaccessible = ChatSession.create!(user: other_user, title: "Private agent", last_message_at: Time.current)
    shared = ChatSession.create!(user: other_user, title: "Shared agent", last_message_at: 4.minutes.ago)
    ChatShare.create!(chat_session: shared, target: user, shared_by_user: other_user)

    calls = []
    provider = Class.new do
      include Syrus::Plugin::ChatIdentityProvider

      define_singleton_method(:chat_group_ownership) do |user:|
        calls << user.id
        {
          key: "test-agents",
          label: "Test agents",
          chat_session_ids: [ older.id, newest.id, inaccessible.id, shared.id ]
        }
      end
    end
    Syrus::PluginRegistry.register_direct(:chat_identity_provider, provider)

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    groups = parse_body.fetch("groups")
    expect(calls).to eq([ user.id ])
    expect(groups.find { |group| group.fetch("key") == "test-agents" }).to include(
      "label" => "Test agents",
      "group_by" => "plugin",
      "group_value" => "test-agents"
    )
    expect(groups.find { |group| group.fetch("key") == "test-agents" }.fetch("chats").pluck("id")).to eq([ newest.id, older.id ])
    expect(groups.find { |group| group.fetch("key") == "shared-with-me" }.fetch("chats").pluck("id")).to eq([ shared.id ])
    expect(groups.reject { |group| %w[test-agents shared-with-me].include?(group.fetch("key")) }.flat_map { |group| group.fetch("chats") }.pluck("id")).to eq([ ordinary.id ])

    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).and_call_original
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).with(:identity_providers).and_wrap_original do |original, *args|
      original.call(*args) - [ provider ]
    end
    get "/api/v1/app/chats"

    restored_ids = parse_body.fetch("groups").reject { |group| group.fetch("key") == "shared-with-me" }.flat_map { |group| group.fetch("chats") }.pluck("id")
    expect(restored_ids).to contain_exactly(newest.id, older.id, ordinary.id)
  end

  it "paginates a plugin chat group with the ordinary cursor endpoint" do
    sign_in_as(user)
    user.update!(recent_chats_group_size: 5)
    chats = 7.times.map do |index|
      ChatSession.create!(user: user, title: "Agent #{index}", last_message_at: (index + 1).minutes.ago)
    end
    provider = Class.new do
      include Syrus::Plugin::ChatIdentityProvider
      define_singleton_method(:chat_group_ownership) do |user:|
        { key: "test-agents", label: "Test agents", chat_session_ids: user.chat_sessions.where(id: chats).pluck(:id) }
      end
    end
    Syrus::PluginRegistry.register_direct(:chat_identity_provider, provider)

    get "/api/v1/app/chats"
    group = parse_body.fetch("groups").find { |candidate| candidate.fetch("key") == "test-agents" }
    expect(group.fetch("chats").pluck("id")).to eq(chats.first(5).map(&:id))
    expect(group.fetch("has_more")).to be(true)

    get "/api/v1/app/chats/more", params: {
      group_by: "plugin",
      group_key: "test-agents",
      before_id: group.fetch("chats").last.fetch("id"),
      per_group: 5
    }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("chats").pluck("id")).to eq(chats.last(2).map(&:id))
  end

  it "loads more chats for one sidebar group with a cursor" do
    sign_in_as(user)
    user.update!(recent_chats_group_size: 5)
    chats = 7.times.map do |index|
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        title: "Chat #{index}",
        last_message_at: (index + 1).hours.ago
      )
      chat.update_columns(created_at: chat.last_message_at, updated_at: chat.last_message_at)
      chat
    end

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    index_etag = response.headers.fetch("ETag")
    expect(response.headers.fetch("Cache-Control")).to include("private", "max-age=30")
    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |chat| chat["id"] }).to eq(chats.first(5).map(&:id))
    expect(group["has_more"]).to eq(true)

    queries = capture_sql do
      get "/api/v1/app/chats/more", params: { repository_id: repository.id, before_id: group["chats"].last["id"] }
    end

    expect(response).to have_http_status(:ok)
    more_etag = response.headers.fetch("ETag")
    expect(response.headers.fetch("Cache-Control")).to include("private", "max-age=30")
    body = parse_body
    expect(body["chats"].map { |chat| chat["id"] }).to eq(chats.last(2).map(&:id))
    expect(body["has_more"]).to eq(false)
    single = capture_sql do
      get "/api/v1/app/chats/more", params: { repository_id: repository.id, before_id: chats[-2].id }
    end
    expect(parse_body.fetch("chats").pluck("id")).to eq([ chats.last.id ])
    expect_batched_reads(single, queries, %w[spawned_processes])

    get "/api/v1/app/chats", headers: { "If-None-Match" => index_etag }
    expect(response).to have_http_status(:not_modified)

    get "/api/v1/app/chats/more",
      params: { repository_id: repository.id, before_id: group["chats"].last["id"] },
      headers: { "If-None-Match" => more_etag }
    expect(response).to have_http_status(:not_modified)
  end

  it "honors a configured sidebar group size below five" do
    expect(user.recent_chats_group_size).to eq(10)
    sign_in_as(user)
    chats = 4.times.map do |index|
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        title: "Chat #{index}",
        last_message_at: (index + 1).hours.ago
      )
      chat.update_columns(created_at: chat.last_message_at, updated_at: chat.last_message_at)
      chat
    end

    user.update!(recent_chats_group_size: 3)

    get "/api/v1/app/chats"

    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |chat| chat["id"] }).to eq(chats.first(3).map(&:id))
    expect(group["has_more"]).to eq(true)
  end

  it "orders pinned sidebar chats before unpinned chats in each group" do
    sign_in_as(user)
    unpinned_recent = ChatSession.create!(user: user, repository: repository, title: "Recent", last_message_at: 1.hour.ago)
    pinned_older = ChatSession.create!(user: user, repository: repository, title: "Pinned", pinned: true, last_message_at: 2.days.ago)

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |chat| chat["id"] }).to eq([ pinned_older.id, unpinned_recent.id ])
    expect(group["chats"].first["pinned"]).to eq(true)
  end

  it "toggles chat pinning for the owner only" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Plan")
    chat.messages.create!(role: "user", content: { "text" => "This transcript should not be reloaded." })

    queries = capture_sql do
      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { pinned: true } }
    end

    expect(response).to have_http_status(:ok)
    expect(chat.reload.pinned?).to eq(true)
    expect(parse_body.dig("chat", "pinned")).to eq(true)
    expect(parse_body).not_to have_key("messages")
    expect(queries.grep(/FROM ["`]?chat_messages["`]?/i)).to be_empty

    patch "/api/v1/app/chats/#{chat.id}", params: { pinned: false }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.pinned?).to eq(false)

    other_user = Factories.user
    sign_in_as(other_user)
    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { pinned: true } }

    expect(response).to have_http_status(:forbidden)
    expect(chat.reload.pinned?).to eq(false)
  end

  it "does not load hidden chats when paginating one sidebar group" do
    sign_in_as(user)
    user.update!(recent_chats_group_size: 5)
    chats = 7.times.map do |index|
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        title: "Chat #{index}",
        last_message_at: (index + 1).hours.ago,
        hidden_at: index == 5 ? Time.current : nil
      )
      chat.update_columns(created_at: chat.last_message_at, updated_at: chat.last_message_at)
      chat
    end

    get "/api/v1/app/chats"
    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }

    get "/api/v1/app/chats/more", params: { repository_id: repository.id, before_id: group["chats"].last["id"] }

    expect(response).to have_http_status(:ok)
    expect(parse_body["chats"].map { |chat| chat["id"] }).to eq([ chats.last.id ])
  end

  it "filters recent sidebar chats by requested visibility status" do
    sign_in_as(user)
    active_chat = ChatSession.create!(user: user, repository: repository, title: "Active chat", last_message_at: 1.hour.ago)
    hidden_chat = ChatSession.create!(user: user, repository: repository, title: "Hidden chat", hidden_at: Time.current, last_message_at: 2.hours.ago)

    get "/api/v1/app/chats", params: { status: "hidden" }

    expect(response).to have_http_status(:ok)
    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |chat| chat["id"] }).to eq([ hidden_chat.id ])

    get "/api/v1/app/chats", params: { status: "all" }

    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |chat| chat["id"] }).to contain_exactly(active_chat.id, hidden_chat.id)
  end

  # Regression: the sidebar asked ProviderAvailability for each provider
  # separately, and every one of those calls built its own evidence Batch and
  # rescanned provider_availability_evidences. A chat list spanning several
  # providers therefore paid one full scan per provider. Batch once, then the
  # per-provider lookups read the warmed per-request cache.
  it "batches provider availability evidence once for the whole chat list" do
    sign_in_as(user)
    scans = lambda do
      capture_sql do
        get "/api/v1/app/chats", params: { chat_types: "agent" }
        expect(response).to have_http_status(:ok)
      end.grep(/provider_availability_evidences/i).size
    end
    ChatSession.create!(user: user, title: "Claude chat", chat_provider: "claude", last_message_at: 1.minute.ago)
    baseline = scans.call
    expect(parse_body.fetch("provider_availability")).to have_key("claude")

    ChatSession.create!(user: user, title: "Codex chat", chat_provider: "codex", last_message_at: 2.minutes.ago)
    expect(scans.call).to be <= baseline
    providers = parse_body.fetch("groups").flat_map { |group| group.fetch("chats").pluck("effective_chat_provider") }.uniq
    expect(providers).to include("claude", "codex")
    expect(parse_body.fetch("provider_availability").keys).to match_array(providers)
  end

  it "filters recent sidebar chats by derived chat type" do
    sign_in_as(user)
    Factories.user
    allow_any_instance_of(PlatformIdentity::PlatformConfig::Slack).to receive(:configured?).and_return(true)
    Factories.platform_identity(user: user, platform: "slack", external_id: "tg-1", external_handle: "user", linked_at: Time.current)
    agent_chat = ChatSession.create!(user: user, title: "Agent chat", conversation_kind: "direct", last_message_at: 1.minute.ago)
    group_chat = ChatSession.create!(user: user, title: "Group chat", conversation_kind: "group", last_message_at: 2.minutes.ago)
    external_chat = ChatSession.create!(user: user, title: "External chat", origin_platform: "slack", last_message_at: 3.minutes.ago)

    get "/api/v1/app/chats", params: { chat_types: "agent,external", group_by: "chat_type" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["available_chat_types"]).to include("agent", "group", "external")
    groups = parse_body["groups"].index_by { |group| group["key"] }
    expect(groups.keys).to eq(%w[chat_type-agent chat_type-external])
    expect(groups.fetch("chat_type-agent")["chats"].map { |chat| chat["id"] }).to eq([ agent_chat.id ])
    expect(groups.fetch("chat_type-agent")["chats"].first).to include(
      "conversation_kind" => "direct",
      "origin_platform" => nil,
      "chat_type" => "agent"
    )
    expect(groups.fetch("chat_type-external")["chats"].map { |chat| chat["id"] }).to eq([ external_chat.id ])
    expect(parse_body.to_s).not_to include(group_chat.title)
  end

  it "groups recent sidebar chats by chat type in stable order with optional empty groups" do
    sign_in_as(user)
    Factories.user
    allow_any_instance_of(PlatformIdentity::PlatformConfig::Slack).to receive(:configured?).and_return(true)
    Factories.platform_identity(user: user, platform: "slack", external_id: "tg-2", linked_at: Time.current)
    group_chat = ChatSession.create!(user: user, title: "Group chat", conversation_kind: "group", last_message_at: 1.minute.ago)
    external_chat = ChatSession.create!(user: user, title: "External chat", origin_platform: "slack", last_message_at: 2.minutes.ago)

    get "/api/v1/app/chats", params: { group_by: "chat_type", chat_types: "agent,group,external", show_empty_groups: "1" }

    expect(response).to have_http_status(:ok)
    groups = parse_body["groups"]
    expect(groups.map { |group| group["key"] }).to eq(%w[chat_type-agent chat_type-group chat_type-external])
    expect(groups.map { |group| group["label"] }).to eq([ "Agent chats", "Group chats", "External chats" ])
    expect(groups[0]["chats"]).to eq([])
    expect(groups[1]["chats"].map { |chat| chat["id"] }).to eq([ group_chat.id ])
    expect(groups[2]["chats"].map { |chat| chat["id"] }).to eq([ external_chat.id ])
  end

  it "groups recent sidebar chats by configured chat agent when more than one is available" do
    sign_in_as(user)
    user.update!(codex_api_key: "sk-test")
    claude_chat = ChatSession.create!(user: user, title: "Claude chat", chat_provider: "claude", last_message_at: 1.minute.ago)
    codex_chat = ChatSession.create!(user: user, title: "Codex chat", chat_provider: "codex", last_message_at: 2.minutes.ago)

    get "/api/v1/app/chats", params: { group_by: "agent", show_empty_groups: "1" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["available_agents"]).to eq([
      { "value" => "claude", "label" => "Claude" },
      { "value" => "codex", "label" => "Codex" }
    ])
    groups = parse_body["groups"].index_by { |group| group["key"] }
    expect(groups.keys).to include("agent-claude", "agent-codex")
    expect(groups.fetch("agent-claude")).to include("label" => "Claude", "group_by" => "agent", "group_value" => "claude")
    expect(groups.fetch("agent-claude")["chats"].map { |chat| chat["id"] }).to eq([ claude_chat.id ])
    expect(groups.fetch("agent-codex")["chats"].map { |chat| chat["id"] }).to eq([ codex_chat.id ])
  end

  it "falls back from agent grouping when the current user has only one configured chat agent" do
    sign_in_as(user)
    ChatSession.create!(user: user, title: "Only chat", chat_provider: "claude", last_message_at: 1.minute.ago)

    get "/api/v1/app/chats", params: { group_by: "agent" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["available_agents"]).to eq([ { "value" => "claude", "label" => "Claude" } ])
    expect(parse_body["groups"].map { |group| group["group_by"] }).to eq([ "repository" ])
  end

  it "classifies external chats as external even when their conversation kind is group" do
    sign_in_as(user)
    Factories.user
    allow_any_instance_of(PlatformIdentity::PlatformConfig::Slack).to receive(:configured?).and_return(true)
    Factories.platform_identity(user: user, platform: "slack", external_id: "tg-3", linked_at: Time.current)
    external_group_chat = ChatSession.create!(user: user, title: "External group", conversation_kind: "group", origin_platform: "slack", last_message_at: 1.minute.ago)

    get "/api/v1/app/chats", params: { chat_types: "external" }

    expect(response).to have_http_status(:ok)
    chat = parse_body.dig("groups", 0, "chats", 0)
    expect(chat).to include(
      "id" => external_group_chat.id,
      "conversation_kind" => "group",
      "origin_platform" => "slack",
      "chat_type" => "external"
    )
  end

  it "does not expose group chat type on a single-user instance" do
    sign_in_as(user)
    agent_chat = ChatSession.create!(user: user, title: "Agent chat", conversation_kind: "direct", last_message_at: 2.minutes.ago)
    group_chat = ChatSession.create!(user: user, title: "Group chat", conversation_kind: "group", last_message_at: 1.minute.ago)

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    expect(parse_body["available_chat_types"]).to eq([ "agent" ])
    expect(parse_body.dig("groups", 0, "chats").map { |chat| chat["id"] }).to eq([ group_chat.id, agent_chat.id ])

    get "/api/v1/app/chats", params: { group_by: "chat_type", chat_types: "group" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["available_chat_types"]).not_to include("external")
    expect(parse_body["groups"].map { |group| group["group_by"] }).to eq([ "repository" ])
    expect(parse_body.dig("groups", 0, "chats").map { |chat| chat["id"] }).to eq([ agent_chat.id ])
    expect(parse_body.to_s).not_to include(group_chat.title)
  end

  it "requires both configured platform and current-user identity before exposing external chat type" do
    sign_in_as(user)
    allow_any_instance_of(PlatformIdentity::PlatformConfig::Slack).to receive(:configured?).and_return(false)
    ChatSession.create!(user: user, title: "External chat", origin_platform: "slack", last_message_at: 1.minute.ago)

    get "/api/v1/app/chats"

    expect(parse_body["available_chat_types"]).not_to include("external")

    allow_any_instance_of(PlatformIdentity::PlatformConfig::Slack).to receive(:configured?).and_return(true)
    Factories.platform_identity(user: Factories.user, platform: "slack", external_id: "tg-foreign", linked_at: Time.current)

    get "/api/v1/app/chats"

    expect(parse_body["available_chat_types"]).not_to include("external")

    Factories.platform_identity(user: user, platform: "slack", external_id: "tg-current", linked_at: Time.current)

    get "/api/v1/app/chats"

    expect(parse_body["available_chat_types"]).to include("agent", "group", "external")
  end

  it "groups recent sidebar chats by status and includes empty status groups when requested" do
    sign_in_as(user)
    ChatSession.create!(user: user, title: "Only hidden", hidden_at: Time.current, last_message_at: 1.hour.ago)

    get "/api/v1/app/chats", params: { status: "all", group_by: "status", show_empty_groups: "1" }

    expect(response).to have_http_status(:ok)
    groups = parse_body["groups"].index_by { |group| group["key"] }
    expect(groups.keys).to include("status-unread", "status-active", "status-hidden")
    expect(groups.fetch("status-unread")["label"]).to eq("Unread")
    expect(groups.fetch("status-active")["chats"]).to eq([])
    expect(groups.fetch("status-hidden")["chats"].map { |chat| chat["title"] }).to eq([ "Only hidden" ])
  end

  it "includes empty sidebar groups when no chats match the first group page" do
    sign_in_as(user)
    repository
    member_repository = Factories.repository(user: Factories.user, owner: "shared", name: "widgets")
    RepositoryMembership.create!(repository: member_repository, user: user, role: "read")

    get "/api/v1/app/chats", params: { group_by: "repository", show_empty_groups: "1" }

    expect(response).to have_http_status(:ok)
    groups = parse_body["groups"].index_by { |group| group["key"] }
    expect(groups.keys).to include("general", "repository-#{repository.id}", "repository-#{member_repository.id}")
    expect(groups.fetch("general")["chats"]).to eq([])
    expect(groups.fetch("repository-#{repository.id}")["chats"]).to eq([])
    expect(groups.fetch("repository-#{member_repository.id}")).to include("label" => member_repository.slug, "chats" => [])
    expect(parse_body["groups_has_more"]).to eq(false)
    expect(parse_body["groups_next_offset"]).to be_nil
  end

  it "keeps repository groups for accessible chats attached to repositories owned by another user" do
    owner = Factories.user
    member_repository = Factories.repository(user: owner, owner: "shared", name: "member-repo")
    participant_repository = Factories.repository(user: owner, owner: "shared", name: "participant-repo")
    RepositoryMembership.create!(repository: member_repository, user: user, role: "write")
    member_chat = ChatSession.create!(
      user: user,
      repository: member_repository,
      title: "Member repository chat",
      last_message_at: 2.minutes.ago
    )
    participant_chat = ChatSession.create!(
      user: owner,
      repository: participant_repository,
      title: "Participant repository chat",
      conversation_kind: "group",
      last_message_at: 1.minute.ago
    )
    participant_chat.chat_participants.create!(user: user, role: "member")
    sign_in_as(user)

    get "/api/v1/app/chats", params: { group_by: "repository" }

    expect(response).to have_http_status(:ok)
    groups = parse_body["groups"].index_by { |group| group["key"] }
    expect(groups.fetch("repository-#{member_repository.id}")).to include(
      "label" => member_repository.slug,
      "chats" => [ include("id" => member_chat.id) ]
    )
    expect(groups.fetch("repository-#{participant_repository.id}")).to include(
      "label" => participant_repository.slug,
      "chats" => [ include("id" => participant_chat.id) ]
    )
  end

  it "puts unread sidebar chats in a separate status group before active and hidden groups" do
    sign_in_as(user)
    unread_chat = ChatSession.create!(
      user: user,
      title: "Unread chat",
      last_message_at: 1.minute.ago,
      last_read_at: 1.hour.ago
    )
    read_chat = ChatSession.create!(
      user: user,
      title: "Read chat",
      last_message_at: 2.minutes.ago,
      last_read_at: Time.current
    )
    hidden_chat = ChatSession.create!(
      user: user,
      title: "Hidden chat",
      hidden_at: Time.current,
      last_message_at: 3.minutes.ago,
      last_read_at: Time.current
    )

    get "/api/v1/app/chats", params: { status: "all", group_by: "status" }

    expect(response).to have_http_status(:ok)
    groups = parse_body["groups"]
    expect(groups.map { |group| group["key"] }).to eq(%w[status-unread status-active status-hidden])
    expect(groups.first["chats"].map { |chat| chat["id"] }).to eq([ unread_chat.id ])
    expect(groups.second["chats"].map { |chat| chat["id"] }).to eq([ read_chat.id ])
    expect(groups.third["chats"].map { |chat| chat["id"] }).to eq([ hidden_chat.id ])
  end

  it "pages additional unread sidebar chats within the status group" do
    sign_in_as(user)
    unread_chats = 7.times.map do |index|
      chat = ChatSession.create!(
        user: user,
        title: "Unread #{index}",
        last_message_at: (index + 1).minutes.ago,
        last_read_at: nil
      )
      chat.update_columns(created_at: chat.last_message_at, updated_at: chat.last_message_at)
      chat
    end
    ChatSession.create!(user: user, title: "Read", last_message_at: 30.minutes.ago, last_read_at: Time.current)

    get "/api/v1/app/chats", params: { group_by: "status", per_group: "5" }

    expect(response).to have_http_status(:ok)
    group = parse_body["groups"].find { |candidate| candidate["key"] == "status-unread" }
    expect(group["chats"].map { |chat| chat["id"] }).to eq(unread_chats.first(5).map(&:id))
    expect(group["has_more"]).to eq(true)

    get "/api/v1/app/chats/more", params: { group_by: "status", group_key: "unread", before_id: group["chats"].last["id"], per_group: "5" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["chats"].map { |chat| chat["id"] }).to eq(unread_chats.last(2).map(&:id))
    expect(parse_body["has_more"]).to eq(false)
  end

  it "sorts sidebar chats by name within pinned bands" do
    sign_in_as(user)
    beta = ChatSession.create!(user: user, repository: repository, title: "Beta", last_message_at: 1.minute.ago)
    alpha = ChatSession.create!(user: user, repository: repository, title: "Alpha", last_message_at: 2.minutes.ago)
    pinned_zeta = ChatSession.create!(user: user, repository: repository, title: "Zeta", pinned: true, last_message_at: 3.minutes.ago)

    get "/api/v1/app/chats", params: { sort_by: "name" }

    expect(response).to have_http_status(:ok)
    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |chat| chat["id"] }).to eq([ pinned_zeta.id, alpha.id, beta.id ])
  end

  it "uses requested chats per group for initial and additional sidebar pages" do
    sign_in_as(user)
    chats = 7.times.map do |index|
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        title: "Chat #{index}",
        last_message_at: (index + 1).hours.ago
      )
      chat.update_columns(created_at: chat.last_message_at, updated_at: chat.last_message_at)
      chat
    end

    get "/api/v1/app/chats", params: { per_group: "5" }

    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |chat| chat["id"] }).to eq(chats.first(5).map(&:id))
    expect(group["has_more"]).to eq(true)

    get "/api/v1/app/chats/more", params: { group_by: "repository", group_key: repository.id, before_id: group["chats"].last["id"], per_group: "5" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["chats"].map { |chat| chat["id"] }).to eq(chats.last(2).map(&:id))
  end

  describe "chat search" do
    before do
      prepare_search_tables
      sign_in_as(user)
    end

    it "returns FTS-ranked chat results scoped to the current user" do
      weaker_chat = ChatSession.create!(user: user, repository: repository, title: "Weaker")
      stronger_chat = ChatSession.create!(user: user, repository: repository, title: "Stronger")
      other_user = Factories.user
      other_chat = ChatSession.create!(
        user: other_user,
        repository: Factories.repository(user: other_user),
        title: "Private"
      )

      create_indexed_message(weaker_chat, text: "needle deployment")
      stronger = create_indexed_message(stronger_chat, text: "needle needle needle deployment")
      create_indexed_message(other_chat, text: "needle needle needle private")

      get "/api/v1/app/chats/search", params: { q: "needle" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["total"]).to eq(2)
      expect(body["results"].map { |result| result["chat_session_id"] })
        .to eq([ stronger_chat.id, weaker_chat.id ])
      expect(body["results"].first).to include(
        "chat_title" => "Stronger",
        "total_match_count" => 1,
        "has_more_matches" => false
      )
      expect(body["results"].first["top_matches"]).to contain_exactly(
        include("message_id" => stronger.id, "role" => "assistant", "snippet" => a_string_including("<b>needle</b>"))
      )
    end

    it "returns readable highlighted snippets for canonical assistant messages" do
      chat = ChatSession.create!(user: user, repository: repository, title: "Canonical")
      message = ChatMessage.create!(
        chat_session: chat,
        role: "assistant",
        content: [
          { "type" => "thinking", "thinking" => "private needlereasoning" },
          { "type" => "text", "text" => "First needle line.\n" },
          { "type" => "tool_use", "name" => "ignored", "input" => {} },
          { "type" => "text", "text" => "Second visible block." }
        ]
      )
      ChatMessageSearchIndex.insert(message)

      get "/api/v1/app/chats/search", params: { q: "needle" }

      snippet = parse_body.dig("results", 0, "top_matches", 0, "snippet")
      expect(snippet).to include("First <b>needle</b> line.\nSecond visible block.")
      expect(snippet).not_to include("[{", '"type"', "thinking", "needlereasoning", "\\n")
    end

    it "adds plugin badges with one batched identity-provider call for the page" do
      chat = ChatSession.create!(user: user, repository: repository, title: "Decorated")
      create_indexed_message(chat, text: "badgeneedle")
      batches = []
      provider = Class.new do
        include Syrus::Plugin::ChatIdentityProvider
        define_singleton_method(:chat_status_contributions) do |chat_sessions:, user:, **|
          batches << chat_sessions.map(&:id)
          ChatSession.where(id: chat_sessions.map(&:id)).pluck(:id).to_h do |id|
            [ id, { badges: [ { kind: "agent", id: 7, name: "Ada" } ] } ]
          end
        end
      end
      another = ChatSession.create!(user: user, repository: repository, title: "Also decorated")
      create_indexed_message(another, text: "badgeneedle")
      Syrus::PluginRegistry.register_direct(:chat_identity_provider, provider)

      get "/api/v1/app/chats/search", params: { q: "badgeneedle" }

      results = parse_body.fetch("results")
      expect(results.pluck("chat_session_id")).to contain_exactly(chat.id, another.id)
      expect(results).to all(include("badges" => include(include("kind" => "agent", "id" => 7, "name" => "Ada"))))
      expect(batches).to contain_exactly(contain_exactly(chat.id, another.id))
    end

    it "omits hidden chats from search results" do
      visible_chat = ChatSession.create!(user: user, repository: repository, title: "Visible")
      hidden_chat = ChatSession.create!(user: user, repository: repository, title: "Hidden", hidden_at: Time.current)
      visible_message = create_indexed_message(visible_chat, text: "needle visible")
      create_indexed_message(hidden_chat, text: "needle hidden")

      get "/api/v1/app/chats/search", params: { q: "needle" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["results"]).to contain_exactly(
        include("chat_session_id" => visible_chat.id, "top_matches" => include(include("message_id" => visible_message.id)))
      )
      expect(parse_body.to_s).not_to include("Hidden")
    end

    it "filters chats by attached epic without a text query" do
      epic = Factories.epic(user: user, repository: repository, title: "Search UI")
      matching = ChatSession.create!(
        user: user,
        repository: repository,
        title: "Matching",
        updated_at: 1.hour.ago
      )
      nonmatching = ChatSession.create!(
        user: user,
        repository: repository,
        title: "Other",
        updated_at: Time.current
      )
      matching.chat_attachments.create!(attachable: epic)

      get "/api/v1/app/chats/search", params: { epic_id: epic.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body["total"]).to eq(1)
      expect(parse_body["results"]).to contain_exactly(
        { "chat_session_id" => matching.id, "chat_title" => "Matching", "badges" => [] }
      )
      expect(parse_body.to_s).not_to include(nonmatching.title)
    end

    it "intersects text search results with attached epic filters" do
      epic = Factories.epic(user: user, repository: repository, title: "Search UI")
      matching = ChatSession.create!(user: user, repository: repository, title: "Matching")
      text_only = ChatSession.create!(user: user, repository: repository, title: "Text only")
      epic_only = ChatSession.create!(user: user, repository: repository, title: "Epic only")
      matching.chat_attachments.create!(attachable: epic)
      epic_only.chat_attachments.create!(attachable: epic)
      message = create_indexed_message(matching, text: "needle in attached chat")
      create_indexed_message(text_only, text: "needle in detached chat")

      get "/api/v1/app/chats/search", params: { q: "needle", epic_id: epic.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body["total"]).to eq(1)
      expect(parse_body["results"]).to contain_exactly(
        include("chat_session_id" => matching.id, "top_matches" => include(include("message_id" => message.id)))
      )
      expect(parse_body.to_s).not_to include(text_only.title)
      expect(parse_body.to_s).not_to include(epic_only.title)
    end

    it "returns an empty result payload when nothing matches" do
      get "/api/v1/app/chats/search", params: { q: "missing" }

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("results" => [], "total" => 0)
    end

    it "limits matching messages and reports whether more are available" do
      chat = ChatSession.create!(user: user, repository: repository, title: "Memory")
      51.times { |index| create_indexed_message(chat, text: "needle #{index}", role: index.even? ? "user" : "assistant") }

      get "/api/v1/app/chats/search/messages", params: { chat_session_id: chat.id, q: "needle" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["matches"].size).to eq(50)
      expect(parse_body["has_more"]).to eq(true)
      expect(parse_body["matches"]).to all(include("snippet", "role", "created_at"))
    end

    it "does not expand message search for hidden chats" do
      chat = ChatSession.create!(user: user, repository: repository, title: "Memory", hidden_at: Time.current)
      create_indexed_message(chat, text: "needle hidden")

      get "/api/v1/app/chats/search/messages", params: { chat_session_id: chat.id, q: "needle" }

      expect(response).to have_http_status(:not_found)
    end

    it "never returns another user's chats from search or expansion" do
      other_user = Factories.user
      other_chat = ChatSession.create!(
        user: other_user,
        repository: Factories.repository(user: other_user),
        title: "Private"
      )
      create_indexed_message(other_chat, text: "needle private")

      get "/api/v1/app/chats/search", params: { q: "needle" }

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("results" => [], "total" => 0)

      get "/api/v1/app/chats/search/messages", params: { chat_session_id: other_chat.id, q: "needle" }

      expect(response).to have_http_status(:not_found)
    end

    it "returns a shared chat to a participant but not to a non-participant" do
      owner = Factories.user
      participant = Factories.user
      stranger = Factories.user
      shared_chat = ChatSession.create!(user: owner, title: "Shared planning")
      shared_chat.chat_participants.create!(user: participant, role: "member")
      message = create_indexed_message(shared_chat, text: "participantneedle shared details")

      sign_in_as(participant)
      get "/api/v1/app/chats/search", params: { q: "participantneedle" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["results"]).to contain_exactly(
        include("chat_session_id" => shared_chat.id, "top_matches" => include(include("message_id" => message.id)))
      )

      get "/api/v1/app/chats/search/messages", params: { chat_session_id: shared_chat.id, q: "participantneedle" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["matches"]).to contain_exactly(include("message_id" => message.id))

      sign_in_as(stranger)
      get "/api/v1/app/chats/search", params: { q: "participantneedle" }

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("results" => [], "total" => 0)
    end

    it "does not let a dense matching chat hide another matching chat" do
      dense_chat = ChatSession.create!(user: user, repository: repository, title: "Dense")
      other_chat = ChatSession.create!(user: user, repository: repository, title: "Other")
      other_message = create_indexed_message(other_chat, text: "overflowneedle other result")
      connection = SearchRecord.connection
      values = 1_001.times.map do |index|
        [
          connection.quote("overflowneedle overflowneedle overflowneedle dense #{index}"),
          user.id,
          dense_chat.id,
          1_000_000 + index,
          connection.quote("assistant"),
          connection.quote(index.seconds.ago.iso8601)
        ].then { |columns| "(#{columns.join(', ')})" }
      end
      connection.execute(<<~SQL.squish)
        INSERT INTO chat_message_fts
          (content, user_id, chat_session_id, chat_message_id, role, created_at)
        VALUES #{values.join(', ')}
      SQL

      get "/api/v1/app/chats/search", params: { q: "overflowneedle" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["total"]).to eq(2)
      expect(parse_body["results"]).to contain_exactly(
        include("chat_session_id" => dense_chat.id, "total_match_count" => 1_001, "has_more_matches" => true),
        include("chat_session_id" => other_chat.id, "top_matches" => include(include("message_id" => other_message.id)))
      )
    end
  end

  it "marks a chat read for the signed-in user" do
    sign_in_as(user)
    newer_chat = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Newer chat",
      last_message_at: 1.hour.ago
    )
    chat = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Older chat",
      last_message_at: 1.day.ago,
      last_read_at: nil
    )
    chat.update_columns(created_at: 2.days.ago, updated_at: chat.last_message_at)
    newer_chat.update_columns(created_at: 2.hours.ago, updated_at: newer_chat.last_message_at)
    original_updated_at = chat.reload.updated_at
    foreign_chat = ChatSession.create!(user: Factories.user, last_message_at: Time.current, last_read_at: nil)

    patch "/api/v1/app/chats/#{chat.id}/mark_read"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("chat", "id")).to eq(chat.id)
    expect(parse_body.dig("chat", "unread")).to be(false)
    expect(chat.reload.chat_participants.find_by(user: user).last_read_at).to be_present
    expect(chat.updated_at.to_i).to eq(original_updated_at.to_i)
    expect(foreign_chat.reload.chat_participants.first.last_read_at).to be_nil

    get "/api/v1/app/chats"

    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |candidate| candidate.fetch("id") }).to eq([ newer_chat.id, chat.id ])
  end

  it "marks a chat unread for the signed-in user" do
    sign_in_as(user)
    chat = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Read chat",
      last_message_at: 1.hour.ago,
      last_read_at: Time.current
    )
    chat.chat_participants.find_by(user: user).update!(last_read_at: Time.current)
    foreign_chat = ChatSession.create!(user: Factories.user, last_message_at: Time.current, last_read_at: Time.current)
    foreign_chat.chat_participants.first.update!(last_read_at: Time.current)

    patch "/api/v1/app/chats/#{chat.id}/mark_unread"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("chat", "id")).to eq(chat.id)
    expect(chat.reload.chat_participants.find_by(user: user).last_read_at).to be_nil
    expect(foreign_chat.reload.chat_participants.first.last_read_at).to be_present
  end

  it "marks a historical owner chat read by restoring its missing participant row" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current, last_read_at: nil)
    chat.chat_participants.delete_all

    patch "/api/v1/app/chats/#{chat.id}/mark_read"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("chat", "unread")).to be(false)
    participant = chat.reload.chat_participants.find_by(user: user)
    expect(participant).to have_attributes(role: "owner")
    expect(participant.last_read_at).to be_present
  end

  it "marks a historical owner chat unread by restoring its missing participant row" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.hour.ago, last_read_at: Time.current)
    chat.chat_participants.delete_all

    patch "/api/v1/app/chats/#{chat.id}/mark_unread"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("chat", "id")).to eq(chat.id)
    participant = chat.reload.chat_participants.find_by(user: user)
    expect(participant).to have_attributes(role: "owner", last_read_at: nil)
  end

  it "rejects unauthenticated mark_unread requests" do
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.hour.ago, last_read_at: Time.current)

    patch "/api/v1/app/chats/#{chat.id}/mark_unread"

    expect(response).to have_http_status(:unauthorized)
    expect(chat.reload.last_read_at).to be_present
  end

  it "hides and restores a chat for the signed-in user" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Planning", last_message_at: Time.current)

    patch "/api/v1/app/chats/#{chat.id}/hide"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Chat hidden.")
    expect(chat.chat_participants.find_by!(user: user).reload.hidden_at).to be_present

    patch "/api/v1/app/chats/#{chat.id}/unhide"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Chat restored.")
    expect(chat.chat_participants.find_by!(user: user).reload.hidden_at).to be_nil
  end

  it "hides a group chat only for the participant who hid it" do
    chat = ChatSession.create!(user: user, conversation_kind: "group", title: "Shared")
    member = Factories.user
    chat.chat_participants.create!(user: member, role: "member")

    sign_in_as(member)
    patch "/api/v1/app/chats/#{chat.id}/hide"
    expect(response).to have_http_status(:ok)

    get "/api/v1/app/chats"
    expect(parse_body["groups"].flat_map { |group| group["chats"] }.pluck("id")).not_to include(chat.id)

    sign_in_as(user)
    get "/api/v1/app/chats"
    expect(parse_body["groups"].flat_map { |group| group["chats"] }.pluck("id")).to include(chat.id)
  end

  it "forbids a non-owner participant from clearing shared chat history" do
    chat = ChatSession.create!(user: user, conversation_kind: "group")
    member = Factories.user
    chat.chat_participants.create!(user: member, role: "member")
    message = chat.messages.create!(role: "user", content: { "text" => "Keep me" })
    sign_in_as(member)

    delete "/api/v1/app/chats/#{chat.id}/messages"

    expect(response).to have_http_status(:forbidden)
    expect(message.reload.deleted_at).to be_nil
  end

  it "lists hidden chats for recovery in hidden order with shared sidebar context" do
    sign_in_as(user)
    older = ChatSession.create!(user: user, repository: repository, title: "Older", hidden_at: 2.days.ago)
    newer = ChatSession.create!(user: user, title: "Newer", hidden_at: 1.hour.ago)
    baseline = capture_sql { get "/api/v1/app/settings/hidden_chats" }
    third = ChatSession.create!(user: user, title: "Third", hidden_at: 3.hours.ago)
    third.proposals.create!(
      slug: "third-proposal",
      title: "Third proposal",
      body: "Inspect hidden context batching.",
      state: "proposed"
    )
    ChatSession.create!(user: user, title: "Visible")
    ChatSession.create!(user: Factories.user, title: "Foreign", hidden_at: Time.current)

    queries = capture_sql { get "/api/v1/app/settings/hidden_chats" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["chats"].map { |chat| chat["id"] }).to eq([ newer.id, third.id, older.id ])
    expect(body["chats"].first).to include(
      "title" => "Newer",
      "repository" => nil,
      "hidden_at" => newer.hidden_at.iso8601,
      "app_unhide_path" => "/api/v1/app/chats/#{newer.id}/unhide"
    )
    expect(body["chats"][2]["repository"]).to include("slug" => "acme/widgets")
    expect(body).to include("total" => 3, "page" => 1, "per_page" => 20, "total_pages" => 1)
    expect(body.to_s).not_to include("Visible")
    expect(body.to_s).not_to include("Foreign")

    expect_batched_reads(baseline, queries, %w[chat_proposals spawned_processes])
  end

  it "renames a chat for the signed-in user" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Old title", last_message_at: Time.current)

    post "/api/v1/app/chats/#{chat.id}/rename", params: { name: "  Release planning  " }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.title).to eq("Release planning")
    expect(parse_body["message"]).to eq("Chat renamed.")
    expect(parse_body.dig("chat", "title")).to eq("Release planning")
    expect(parse_body).not_to have_key("messages")
  end

  it "clears a failed-generation fallback flag on rename so ChatTitleJob will not later overwrite it" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: repository.name, title_auto_fallback: true, last_message_at: Time.current)

    post "/api/v1/app/chats/#{chat.id}/rename", params: { name: "Release planning" }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.title).to eq("Release planning")
    expect(chat.title_auto_fallback).to eq(false)
  end

  it "rejects invalid chat rename names" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Old title", last_message_at: Time.current)

    post "/api/v1/app/chats/#{chat.id}/rename", params: { name: " " }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.name_blank"))
    expect(chat.reload.title).to eq("Old title")

    post "/api/v1/app/chats/#{chat.id}/rename", params: { name: "a" * (ChatSession::TITLE_MAX_LENGTH + 1) }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.name_too_long", max: ChatSession::TITLE_MAX_LENGTH))
    expect(chat.reload.title).to eq("Old title")
  end

  it "accepts rename titles up to the 120-character limit" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Old title", last_message_at: Time.current)

    post "/api/v1/app/chats/#{chat.id}/rename", params: { name: "a" * ChatSession::TITLE_MAX_LENGTH }

    expect(response).to have_http_status(:ok)
    expect(ChatSession::TITLE_MAX_LENGTH).to eq(120)
    expect(chat.reload.title).to eq("a" * 120)
  end

  describe "PATCH /api/v1/app/chats/:id/unarchive" do
    it "restores history and worker artifacts without restarting old work or sharing" do
      prepare_search_tables
      sign_in_as(user)
      chat = ChatSession.create!(user:, title: "History", share_token: SecureRandom.uuid)
      old = chat.messages.create!(role: "user", content: { "text" => "Catapult research" })
      wakeup = chat.wakeups.create!(user:, prompt: "Follow up", fire_at: 1.hour.from_now)
      chat.chat_shares.create!(target: Factories.user, shared_by_user: user)
      ChatMessageSearchIndex.insert(old)
      original_root = ENV["SYRUS_DATA_ROOT"]
      Dir.mktmpdir do |root|
        ENV["SYRUS_DATA_ROOT"] = root
        path = ChatWorkspace.ensure_root!(chat)
        delete "/api/v1/app/chats/#{chat.id}"
        ChatSessionCleanupJob.perform_now(chat.id, path.to_s)
        expect(path).not_to exist
        expect(ChatMessageSearchIndex.indexed?(old.id)).to be(false)

        patch "/api/v1/app/chats/#{chat.id}/unarchive"
        expect(response).to have_http_status(:ok)
        expect(chat.reload).to have_attributes(deleted_at: nil, deleted_by_user_id: nil, stop_requested_at: nil,
          current_turn_message_id: nil, turn_in_flight: false, share_token: nil)
        expect(chat.chat_shares).to be_empty
        expect(wakeup.reload.state).to eq("cancelled")
        expect(chat.begin_turn_for!(old)).to be(false)
        perform_enqueued_jobs(only: ChatSessionRestoreJob)
        ChatSessionCleanupJob.perform_now(chat.id, path.to_s)
        expect(path).to exist
        expect(ChatMessageSearchIndex.indexed?(old.id)).to be(true)
        get "/api/v1/app/chats/#{chat.id}"
        expect(response).to have_http_status(:ok)
        expect(parse_body.fetch("messages").pluck("id")).to include(old.id)
        fresh = chat.messages.create!(role: "user", content: { "text" => "Continue" })
        expect(chat.begin_turn_for!(fresh)).to be(true)
        chat.update!(stop_requested_at: Time.current)
        patch "/api/v1/app/chats/#{chat.id}/unarchive"
        expect(response).to have_http_status(:ok)
        expect(chat.reload.current_turn_message_id).to eq(fresh.id)
        expect(chat.stop_requested_at).to be_present
      ensure
        ENV["SYRUS_DATA_ROOT"] = original_root
      end
    end

    it "denies a participant and preserves personal visibility on owner restore" do
      chat = ChatSession.create!(user:, conversation_kind: "group")
      member = Factories.user
      chat.chat_participants.create!(user: member, role: "member")
      participant = chat.chat_participants.find_by!(user:)
      participant.update!(hidden_at: Time.current)
      chat.soft_delete_by!(user)
      sign_in_as(member)
      patch "/api/v1/app/chats/#{chat.id}/unarchive"
      expect(response).to have_http_status(:forbidden)
      expect(chat.reload).to be_deleted
      sign_in_as(user)
      patch "/api/v1/app/chats/#{chat.id}/unarchive"
      expect(chat.reload).not_to be_deleted
      expect(participant.reload.hidden_at).to be_present
    end
  end

  describe "DELETE /api/v1/app/chats/:id" do
    it "forbids a non-owner participant from deleting the shared chat" do
      chat = ChatSession.create!(user: user, conversation_kind: "group")
      member = Factories.user
      chat.chat_participants.create!(user: member, role: "member")
      sign_in_as(member)

      delete "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:forbidden)
      expect(chat.reload.deleted_at).to be_nil
    end

    it "soft-deletes the chat, keeps dependent rows for audit, cleans search index/workspace/agent homes via the worker job, and hides it from listing/show" do
      prepare_search_tables
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, title: "Doomed", last_message_at: Time.current)
      message = chat.messages.create!(role: "user", content: { "text" => "Catapult research" })
      chat.messages.create!(role: "assistant", content: { "text" => "Done." })
      bookmark = message.bookmarks.create!(label: "Catapults", kind: "topic")
      queued = chat.chat_queued_messages.create!(content: { "text" => "Queued follow-up" })
      proposal = chat.proposals.create!(slug: "catapult-job", title: "Build catapult", body: "Do it.")
      whiteboard = chat.create_whiteboard!
      ChatMessageSearchIndex.insert(message)
      expect(ChatMessageSearchIndex.search("catapult", chat_session_ids: [ chat.id ])).not_to be_empty

      original_data_root = ENV["SYRUS_DATA_ROOT"]
      Dir.mktmpdir("syrus-data-root") do |data_root|
        ENV["SYRUS_DATA_ROOT"] = data_root
        workspace = ChatWorkspace.ensure_root!(chat)
        FileUtils.touch(workspace.join("scratch.txt"))
        agent_home = ChatWorkspace.agent_home_for(chat, "codex")
        FileUtils.mkdir_p(agent_home.to_s)
        recorded_workspace_path = chat.reload.workspace_path
        expect(File.directory?(workspace)).to be(true)

        expect {
          delete "/api/v1/app/chats/#{chat.id}"
        }.to have_enqueued_job(ChatSessionCleanupJob).with(chat.id, recorded_workspace_path).on_queue("chat")

        expect(response).to have_http_status(:ok)
        expect(parse_body["message"]).to eq("Chat archived.")

        # The request itself only marks the row deleted; the filesystem +
        # FTS cleanup runs post-commit on the worker (the web pod doesn't
        # mount the workspace PVC).
        expect(File.directory?(workspace)).to be(true)

        ChatSessionCleanupJob.perform_now(chat.id, recorded_workspace_path)

        expect(File.exist?(workspace)).to be(false)
        expect(File.exist?(agent_home)).to be(false)
      ensure
        ENV["SYRUS_DATA_ROOT"] = original_data_root
      end

      chat.reload
      expect(chat.deleted_at).to be_present
      expect(chat.deleted_by_user).to eq(user)
      # Associated records are left untouched in the DB for audit.
      expect(ChatMessage.where(chat_session_id: chat.id).count).to eq(2)
      expect(ChatBookmark.exists?(bookmark.id)).to be(true)
      expect(ChatQueuedMessage.exists?(queued.id)).to be(true)
      expect(ChatProposal.exists?(proposal.id)).to be(true)
      expect(Whiteboard::Board.exists?(whiteboard.id)).to be(true)
      expect(ChatAttachment.where(chat_session_id: chat.id)).not_to be_empty
      expect(ChatMessageSearchIndex.search("catapult", chat_session_ids: [ chat.id ])).to be_empty

      # A soft-deleted chat is invisible to both the operator and the agent.
      get "/api/v1/app/chats/#{chat.id}"
      expect(response).to have_http_status(:not_found)

      get "/api/v1/app/chats"
      all_chat_ids = parse_body["groups"].flat_map { |group| group["chats"] }.map { |c| c["id"] }
      expect(all_chat_ids).not_to include(chat.id)

      get "/api/v1/app/chats", params: { include_archived: "1" }
      archived_chat = parse_body["groups"].flat_map { |group| group["chats"] }.find { |candidate| candidate["id"] == chat.id }
      expect(archived_chat).to include("title" => "Doomed", "archived_at" => chat.deleted_at.iso8601)
    end

    it "does not release JobDependency placeholders when the chat has unmaterialized proposals, since nothing is destroyed" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, title: "Has placeholders")
      proposal = chat.proposals.create!(slug: "upstream-work", title: "Upstream work", body: "First.")
      dependent_job = Factories.job_record(user: user, repository: repository)
      dependency = JobDependency.create!(job: dependent_job, unresolved_chat_proposal: proposal, source: "parsed")

      delete "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body["message"]).to eq("Chat archived.")
      expect(chat.reload.deleted_at).to be_present
      expect(ChatProposal.exists?(proposal.id)).to be(true)
      expect(JobDependency.exists?(dependency.id)).to be(true)
      expect(Job.exists?(dependent_job.id)).to be(true)
    end

    it "soft-deletes and requests a stop while a turn is in flight" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      chat.messages.create!(role: "user", content: { "text" => "Still thinking..." })
      prepare_process = SpawnedProcess.create!(
        kind: "chat_prepare",
        command: "bundle install",
        hostname: "worker-1",
        started_at: Time.current,
        pid: 1234,
        chat_session: chat
      )

      delete "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body["message"]).to eq("Chat archived.")
      expect(chat.reload.deleted_at).to be_present
      expect(chat.stop_requested_at).to be_present
      expect(prepare_process.reload.kill_requested_at).to be_present
      expect(prepare_process.kill_requested_by_user).to eq(user)
    end

    it "404s for another user's chat" do
      other_user = Factories.user(claude_oauth_token: "oat-other")
      other_chat = ChatSession.create!(user: other_user)
      sign_in_as(user)

      delete "/api/v1/app/chats/#{other_chat.id}"

      expect(response).to have_http_status(:not_found)
      expect(other_chat.reload.deleted_at).to be_nil
    end

    it "404s when the chat is already soft-deleted" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      chat.soft_delete_by!(user)

      delete "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "next-step suggestion" do
    it "serializes the stored suggestion in the chat payload" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, suggested_next_step: "Create an Epic from these findings")

      get "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("chat", "suggested_next_step")).to eq("Create an Epic from these findings")
    end

    it "clears the stored suggestion when the operator sends a message" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, suggested_next_step: "Create an Epic from these findings")

      post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Do the other thing instead" } }

      expect(response).to have_http_status(:ok)
      expect(chat.reload.suggested_next_step).to be_nil
      expect(parse_body.dig("chat", "suggested_next_step")).to be_nil
    end
  end

  it "creates a fresh chat with an optional repository attachment" do
    sign_in_as(user)
    user.update!(agent_provider: "codex", chat_provider: "claude")

    expect {
      post "/api/v1/app/chats", params: { repository_id: repository.id }
    }.to change(ChatSession, :count).by(1)

    expect(response).to have_http_status(:created)
    chat = ChatSession.last
    expect(chat.user).to eq(user)
    expect(chat.chat_provider).to eq("claude")
    expect(chat.effective_chat_provider).to eq("claude")
    expect(chat.title).to be_nil
    expect(chat).not_to be_title_pending
    expect(chat.attached_repositories).to contain_exactly(repository)
    expect(parse_body).to include("message" => "Chat created.", "redirect_to" => chat_path(chat))
    expect(parse_body.dig("chat", "title")).to eq("widgets")
    expect(parse_body.dig("chat", "title_pending")).to eq(false)
    expect(parse_body.dig("chat", "repository", "slug")).to eq("acme/widgets")
    expect(parse_body.fetch("chat")).not_to have_key("chat_provider")
    expect(parse_body.dig("chat", "effective_chat_provider")).to eq("claude")
  end

  it "creates an empty chat session without a first message" do
    sign_in_as(user)
    user.update!(chat_provider: "claude")
    repository

    expect {
      post "/api/v1/app/chats"
    }.to change(ChatSession, :count).by(1)

    expect(response).to have_http_status(:created)
    chat = ChatSession.last
    expect(chat.user).to eq(user)
    expect(chat.chat_provider).to eq("claude")
    expect(chat.effective_chat_provider).to eq("claude")
    expect(chat.repository).to eq(repository)
    expect(chat.last_message_at).to be_nil
    expect(chat.messages).to be_empty
    expect(ChatTurnJob).not_to have_been_enqueued
    expect(ChatTitleJob).not_to have_been_enqueued
    expect(parse_body).to include("message" => "Chat created.", "redirect_to" => chat_path(chat))
  end

  it "creates a chat pinned to a valid configured provider" do
    sign_in_as(user)
    user.update!(codex_api_key: "sk-test", chat_provider: "claude")

    expect {
      post "/api/v1/app/chats", params: { repository_id: repository.id, chat_provider: "codex", chat_message: { text: "Use Codex for this" } }
    }.to change(ChatSession, :count).by(1)
      .and change(ChatMessage, :count).by(1)

    expect(response).to have_http_status(:created)
    chat = ChatSession.last
    expect(chat.chat_provider).to eq("codex")
    expect(chat.messages.last.content["text"]).to eq("Use Codex for this")
    expect(parse_body.dig("chat", "effective_chat_provider")).to eq("codex")
  end

  it "creates an empty chat pinned to a valid configured provider before the first turn" do
    sign_in_as(user)
    user.update!(codex_api_key: "sk-test", chat_provider: "claude")

    expect {
      post "/api/v1/app/chats", params: { repository_id: repository.id, chat_provider: "codex" }
    }.to change(ChatSession, :count).by(1)
      .and change(ChatMessage, :count).by(0)

    expect(response).to have_http_status(:created)
    chat = ChatSession.last
    expect(chat.chat_provider).to eq("codex")
    expect(chat.messages).to be_empty
  end

  it "rejects an unknown provider during chat creation" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/chats", params: { chat_provider: "unknown" }
    }.not_to change(ChatSession, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
  end

  it "rejects a known but unconfigured provider during chat creation" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/chats", params: { chat_provider: "codex" }
    }.not_to change(ChatSession, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
  end

  it "includes the chat session's revision so the frontend entity store can order/dedupe events against this snapshot" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("chat", "entity_revision")).to eq(chat.reload.entity_revision)
    expect(parse_body.dig("chat", "entity_revision")).to be > 0
  end

  it "returns provider switch metadata for configured explicit providers" do
    sign_in_as(user)
    user.update!(codex_api_key: "sk-test")
    chat = ChatSession.create!(user: user, repository: repository)

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(chat.reload.chat_provider).to eq("claude")
    expect(parse_body.dig("paths", "app_switch_provider_path")).to be_nil

    get "/api/v1/app/bootstrap"
    expect(parse_body.dig("chat_capabilities", "chat_provider_options")).to include(
      include("value" => "claude", "label" => "Claude", "configured" => true),
      include("value" => "codex", "label" => "Codex", "configured" => true)
    )
  end

  it "keeps an existing chat provider stable when the user's default changes" do
    sign_in_as(user)
    user.update!(codex_api_key: "sk-test", chat_provider: "claude")
    chat = ChatSession.create!(user: user, repository: repository)
    chat.messages.create!(role: "user", content: { "text" => "Keep this provider" })

    user.update!(chat_provider: "codex")
    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(chat.reload.chat_provider).to eq("claude")
    expect(parse_body.dig("chat", "chat_provider")).to eq("claude")
    expect(parse_body.dig("chat", "effective_chat_provider")).to eq("claude")
  end

  it "does not change chat provider through the generic chat update endpoint" do
    sign_in_as(user)
    user.update!(codex_api_key: "sk-test")
    chat = ChatSession.create!(user: user, repository: repository)

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { chat_provider: "codex" } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.provider_switch_endpoint_required"))
    expect(chat.reload.chat_provider).to eq("claude")
  end

  it "updates chat mode to planning or coding and returns it in the payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    Feature.find_or_create_by!(slug: "coding_mode") { |f| f.category = "Labs"; f.name = "Coding Mode" }.update!(enabled: true)

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "planning" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.mode).to eq("planning")
    expect(parse_body.dig("chat", "mode")).to eq("planning")

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "coding" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.mode).to eq("coding")
    expect(parse_body.dig("chat", "mode")).to eq("coding")

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.mode).to be_nil
    expect(parse_body.dig("chat", "mode")).to be_nil
  end

  it "rejects local mode when the local_mode feature flag is off" do
    sign_in_as(user)
    Feature.find_or_initialize_by(slug: "local_mode")
           .update!(category: "Labs", name: "Local Mode", enabled: false)
    chat = ChatSession.create!(user: user, repository: repository)

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "local" } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.local_mode_disabled"))
    expect(chat.reload.mode).to be_nil
  end

  it "accepts local mode when the local_mode feature flag is on" do
    sign_in_as(user)
    Feature.find_or_initialize_by(slug: "local_mode")
           .update!(category: "Labs", name: "Local Mode", enabled: true)
    chat = ChatSession.create!(user: user, repository: repository)

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "local" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.mode).to eq("local")
    expect(parse_body.dig("chat", "mode")).to eq("local")
    expect(parse_body).not_to have_key("messages")
  end

  it "rejects an unknown mode value" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "turbo" } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.invalid_mode", modes: ChatSession::MODES.join(", ")))
    expect(chat.reload.mode).to be_nil
  end

  it "updates chat_effort and returns it in the payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { chat_effort: "medium" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.chat_effort).to eq("medium")
    expect(parse_body.dig("chat", "chat_effort")).to eq("medium")

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { chat_effort: "high" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.chat_effort).to eq("high")
    expect(parse_body.dig("chat", "chat_effort")).to eq("high")

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { chat_effort: "" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.chat_effort).to be_nil
    expect(parse_body.dig("chat", "chat_effort")).to be_nil
    expect(parse_body).not_to have_key("messages")
  end

  it "rejects an unknown chat_effort value" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { chat_effort: "ultra" } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.invalid_effort", levels: ChatSession::EFFORT_LEVELS.join(", ")))
    expect(chat.reload.chat_effort).to be_nil
  end

  it "enqueues title generation when an unstarted chat receives its first message" do
    sign_in_as(user)

    post "/api/v1/app/chats", params: { repository_id: repository.id }
    chat = ChatSession.last

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Build the calendar" } }
    }.to change(ChatMessage, :count).by(1)
      .and have_enqueued_job(ChatTitleJob).with(chat.id, kind_of(Integer))
      .and have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

    expect(response).to have_http_status(:ok)
    expect(chat.reload.title).to be_nil
    expect(chat).to be_title_pending
    expect(chat.chat_provider).to eq("claude")
  end

  it "creates the onboarding chat attached to the first repository, seeded and flagged" do
    sign_in_as(user)
    user.update!(agent_provider: "codex", chat_provider: "claude")
    repository

    expect {
      post "/api/v1/app/chats/onboarding"
    }.to change(ChatSession, :count).by(1)
      .and change(ChatMessage, :count).by(1)
      .and have_enqueued_job(ChatTurnJob)

    expect(response).to have_http_status(:created)
    chat = ChatSession.last
    expect(chat.onboarding?).to be true
    expect(chat.chat_provider).to eq("claude")
    expect(chat.effective_chat_provider).to eq("claude")
    expect(chat.repository).to eq(repository)
    expect(chat.messages.last.role).to eq("user")
    expect(chat.messages.last.content["text"]).to include("setting up Syrus")
    expect(parse_body).to include("redirect_to" => chat_path(chat))
  end

  it "creates the onboarding chat even with no repository yet" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/chats/onboarding"
    }.to change(ChatSession, :count).by(1)

    expect(ChatSession.last.repository).to be_nil
    expect(ChatSession.last.onboarding?).to be true
  end

  it "is idempotent — a second onboarding request returns the existing chat" do
    sign_in_as(user)
    repository
    post "/api/v1/app/chats/onboarding"
    existing = ChatSession.last

    expect {
      post "/api/v1/app/chats/onboarding"
    }.not_to change(ChatSession, :count)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("redirect_to" => chat_path(existing))
  end

  it "does not create a chat with an archived repository attachment" do
    sign_in_as(user)
    repository.archive!

    expect {
      post "/api/v1/app/chats", params: { repository_id: repository.id }
    }.not_to change(ChatSession, :count)

    expect(response).to have_http_status(:not_found)
  end

  describe "creating group chats with participant_user_ids" do
    it "creates a direct chat when participant_user_ids is absent" do
      sign_in_as(user)

      post "/api/v1/app/chats"

      expect(response).to have_http_status(:created)
      chat = ChatSession.last
      expect(chat.conversation_kind).to eq("direct")
      expect(chat.chat_participants.count).to eq(1)
    end

    it "creates a group chat with member participants for each requested id" do
      sign_in_as(user)
      other_user = Factories.user
      third_user = Factories.user
      repository

      expect {
        post "/api/v1/app/chats", params: { participant_user_ids: [ other_user.id, third_user.id ] }
      }.to change(ChatSession, :count).by(1)

      expect(response).to have_http_status(:created)
      chat = ChatSession.last
      expect(chat.conversation_kind).to eq("group")
      expect(chat.repository).to eq(repository)
      expect(chat.participants).to contain_exactly(user, other_user, third_user)
      expect(chat.chat_participants.find_by(user: user).role).to eq("owner")
      expect(chat.chat_participants.find_by(user: other_user).role).to eq("member")
      expect(chat.chat_participants.find_by(user: third_user).role).to eq("member")
    end

    it "creates an explicitly repositoryless group chat" do
      sign_in_as(user)
      other_user = Factories.user
      repository

      post "/api/v1/app/chats", params: { participant_user_ids: [ other_user.id ], repository_id: nil }

      expect(response).to have_http_status(:created)
      expect(ChatSession.last.repository).to be_nil
    end

    it "rejects an unknown participant user id" do
      sign_in_as(user)
      other_user = Factories.user
      bogus_id = other_user.id + 100_000

      expect {
        post "/api/v1/app/chats", params: { participant_user_ids: [ other_user.id, bogus_id ] }
      }.not_to change(ChatSession, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to include(bogus_id.to_s)
    end

    it "rejects participant_user_ids that resolve to zero additional humans" do
      sign_in_as(user)

      expect {
        post "/api/v1/app/chats", params: { participant_user_ids: [ user.id ] }
      }.not_to change(ChatSession, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
    end
  end

  it "includes conversation_kind and participants in the chat show payload for a group chat" do
    sign_in_as(user)
    other_user = Factories.user
    chat = ChatSession.create!(user: user, conversation_kind: "group")
    chat.chat_participants.create!(user: other_user, role: "member")

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("chat", "current_user_id")).to eq(user.id)
    expect(parse_body.dig("chat", "conversation_kind")).to eq("group")
    expect(parse_body.dig("chat", "participants")).to contain_exactly(
      hash_including("id" => user.id, "name" => user.display_name, "role" => "owner"),
      hash_including("id" => other_user.id, "name" => other_user.display_name, "role" => "member")
    )
  end

  it "includes conversation_kind direct and a single participant for a direct chat" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user)

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("chat", "conversation_kind")).to eq("direct")
    expect(parse_body.dig("chat", "participants")).to contain_exactly(
      hash_including("id" => user.id, "name" => user.display_name, "role" => "owner")
    )
  end

  it "creates the first message and enqueues a turn" do
    sign_in_as(user)

    expect {
      post "/api/v1/app/chats", params: { repository_id: repository.id, chat_message: { text: "Map auth" } }
    }.to change(ChatSession, :count).by(1)
      .and change(ChatMessage, :count).by(1)
      .and have_enqueued_job(ChatTitleJob)
      .and have_enqueued_job(ChatTurnJob)

    chat = ChatSession.last
    expect(chat.title).to be_nil
    expect(chat).to be_title_pending
    expect(chat.messages.last.content).to eq("text" => "Map auth")
    expect(parse_body).to include("message" => "Message sent.", "redirect_to" => chat_path(chat))
    expect(parse_body.dig("chat", "title_pending")).to eq(true)
  end

  it "uses a /goal opening objective as the title-generation seed" do
    sign_in_as(user)

    post "/api/v1/app/chats", params: { repository_id: repository.id, chat_message: { text: "/goal plan launch" } }

    expect(response).to have_http_status(:created)
    chat = ChatSession.last
    expect(ChatTitleJob).to have_been_enqueued.with(chat.id, chat.messages.last.id, { message_text: "plan launch" })
  end

  it "rejects inline attachments on the first chat message" do
    sign_in_as(user)
    attachment = {
      name: "aqueduct.png",
      mime_type: "image/png",
      data: Base64.strict_encode64("image-bytes"),
      ignored: "drop me"
    }

    post "/api/v1/app/chats", params: {
      repository_id: repository.id,
      chat_message: {
        text: "Inspect this image",
        attachments: [ attachment ]
      }
    }

    expect(response).to have_http_status(:unprocessable_content)
  end

  it "accepts an empty-text message that carries an attachment (the media is the message)" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user)
    stored = create_stored_attachment(chat, name: "shot.png", mime_type: "image/png", bytes: "bytes")
    attachment = { id: stored.id }

    post "/api/v1/app/chats/#{chat.id}/message", params: {
      chat_message: { text: "", attachments: [ attachment ] }
    }

    expect(response).to have_http_status(:ok)
    message = chat.reload.messages.where(role: "user").last
    expect(message.content["text"]).to eq("")
    expect(message.content["attachments"].first["name"]).to eq("shot.png")
  end

  it "still rejects an empty-text message with no attachments" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user)

    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "   " } }

    expect(response).to have_http_status(:unprocessable_content)
  end

  describe "group chat mention gating" do
    it "does not enqueue a ChatTurnJob for an unmentioned message with 2+ human participants" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, conversation_kind: "group")
      chat.chat_participants.create!(user: Factories.user, role: "member")

      expect {
        post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Hello everyone" } }
      }.to change(ChatMessage, :count).by(1)

      expect(ChatTurnJob).not_to have_been_enqueued
      expect(response).to have_http_status(:ok)
      expect(chat.reload).not_to be_turn_in_flight
      expect(chat.messages.last.mentions).to eq([])
    end

    it "enqueues a ChatTurnJob when the message mentions @syrus with 2+ human participants" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, conversation_kind: "group")
      chat.chat_participants.create!(user: Factories.user, role: "member")

      expect {
        post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "hey @syrus, can you help?" } }
      }.to change(ChatMessage, :count).by(1)
        .and have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

      expect(response).to have_http_status(:ok)
      expect(chat.messages.last.mentions).to contain_exactly(include("kind" => "syrus", "id" => "syrus"))
    end

    it "does not treat a longer handle beginning with syrus as an agent mention" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, conversation_kind: "group")
      chat.chat_participants.create!(user: Factories.user, role: "member")

      expect {
        post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "ask @syrus-team" } }
      }.not_to have_enqueued_job(ChatTurnJob)

      expect(chat.messages.last.mentions).to eq([])
    end

    it "still enqueues a ChatTurnJob for an unmentioned message with 0-1 human participants" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user)

      expect {
        post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "no mention here" } }
      }.to change(ChatMessage, :count).by(1)
        .and have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

      expect(response).to have_http_status(:ok)
    end

    it "does not enqueue a ChatTurnJob when a new group chat's opening message has no @syrus mention" do
      sign_in_as(user)
      other_user = Factories.user

      expect {
        post "/api/v1/app/chats", params: {
          participant_user_ids: [ other_user.id ],
          chat_message: { text: "hello everyone" }
        }
      }.to change(ChatSession, :count).by(1)
        .and change(ChatMessage, :count).by(1)
        .and have_enqueued_job(ChatTitleJob)

      expect(ChatTurnJob).not_to have_been_enqueued
      chat = ChatSession.last
      expect(chat.conversation_kind).to eq("group")
      expect(response).to have_http_status(:created)
      expect(chat).not_to be_turn_in_flight
      expect(chat.messages.last.mentions).to eq([])
    end

    it "enqueues a ChatTurnJob when a new group chat's opening message mentions @syrus" do
      sign_in_as(user)
      other_user = Factories.user

      expect {
        post "/api/v1/app/chats", params: {
          participant_user_ids: [ other_user.id ],
          chat_message: { text: "hey @syrus, get started" }
        }
      }.to change(ChatSession, :count).by(1)
        .and have_enqueued_job(ChatTurnJob)

      expect(response).to have_http_status(:created)
      expect(ChatSession.last.messages.last.mentions).to contain_exactly(include("kind" => "syrus", "id" => "syrus"))
    end

    it "delivers but does not trigger the agent for an unmentioned enqueue_message in an idle group chat" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, conversation_kind: "group")
      chat.chat_participants.create!(user: Factories.user, role: "member")

      expect {
        post "/api/v1/app/chats/#{chat.id}/queued_messages", params: { chat_message: { text: "Hello everyone" } }
      }.to change(ChatMessage, :count).by(1)

      expect(ChatTurnJob).not_to have_been_enqueued
      expect(response).to have_http_status(:ok)
      expect(chat.reload).not_to be_turn_in_flight
      expect(chat.messages.last.mentions).to eq([])
    end
  end

  it "starts the first-message chat with a pending generated title" do
    sign_in_as(user)

    post "/api/v1/app/chats", params: {
      repository_id: repository.id,
      chat_message: {
        text: "Please build a habit tracker with streaks and calendar heatmaps, and make it work on mobile"
      }
    }

    expect(response).to have_http_status(:created)
    chat = ChatSession.last
    expect(chat.title).to be_nil
    expect(chat).to be_title_pending
    expect(parse_body.dig("chat", "title")).to eq("widgets")
    expect(parse_body.dig("chat", "title_pending")).to eq(true)
    expect(ChatTitleJob).to have_been_enqueued.with(chat.id, chat.messages.last.id)
  end

  it "retries a transient Solid Queue lock when creating the first turn" do
    sign_in_as(user)
    stub_const("ChatSessions::Creator::CHAT_TURN_ENQUEUE_RETRY_DELAYS", [ 0 ])
    lock_pending = true
    lock_error = SolidQueue::Job::EnqueueError.new("ActiveRecord::StatementTimeout: SQLite3::BusyException: database is locked")

    allow(ChatTurnJob.queue_adapter).to receive(:enqueue).and_wrap_original do |method, job, *args, **kwargs|
      if job.is_a?(ChatTurnJob) && lock_pending
        lock_pending = false
        raise lock_error
      end

      method.call(job, *args, **kwargs)
    end

    expect {
      post "/api/v1/app/chats", params: { repository_id: repository.id, chat_message: { text: "Map auth" } }
    }.to change(ChatSession, :count).by(1)
      .and change(ChatMessage, :count).by(1)
      .and have_enqueued_job(ChatTitleJob)
      .and have_enqueued_job(ChatTurnJob)

    expect(response).to have_http_status(:created)
    expect(lock_pending).to be(false), "the first turn never encountered the simulated queue lock"
  end

  it "creates a chat without a repository attachment" do
    sign_in_as(user)
    repository

    expect {
      post "/api/v1/app/chats", params: { repository_id: nil, chat_message: { text: "Map tkadauke/syrus" } }
    }.to change(ChatSession, :count).by(1)
      .and change(ChatMessage, :count).by(1)
      .and have_enqueued_job(ChatTurnJob)

    chat = ChatSession.last
    expect(chat.attached_repositories).to be_empty
    expect(chat.title).to be_nil
    expect(chat.messages.last.content).to eq("text" => "Map tkadauke/syrus")
  end

  it "returns the chat data payload with raw messages" do
    user.update!(chat_provider: "codex", codex_api_key: "sk-test")
    allow(ChatProviders).to receive(:display_name).and_call_original
    allow(ChatProviders).to receive(:display_name).with("codex").and_return("Codex Chat")
    sign_in_as(user)
    document = repository.repository_documents.build(user: user, kind: "file", title: "Launch notes")
    document.file.attach(io: StringIO.new("launch"), filename: "launch.txt", content_type: "text/plain")
    document.save!
    chat = ChatSession.create!(
      user: user,
      repository: repository,
      cumulative_input_tokens: 12_400,
      cumulative_output_tokens: 3_200,
      cumulative_cost_usd: 0.012345,
      last_message_at: Time.current
    )
    ChatSession.create!(
      user: user,
      repository: repository,
      title: "Older chat",
      last_message_at: 2.days.ago
    )
    ChatSession.create!(user: Factories.user, title: "Foreign chat", last_message_at: Time.current)
    message = chat.messages.create!(role: "assistant", content: { "text" => "Discuss **aqueducts**." })
    message.bookmarks.create!(label: "Aqueducts", kind: "topic")
    question = chat.agent_questions.create!(questions: [ { "question" => "Which path?", "options" => [ "Fast", "Careful" ], "multiple" => false } ], asked_at: Time.current)
    chat.create_whiteboard!(
      scene_json: {
        "elements" => [ { "id" => "box-1", "type" => "rectangle" } ],
        "appState" => { "viewBackgroundColor" => "#ffffff" },
        "files" => { "file-1" => { "id" => "file-1", "dataURL" => "data:image/png;base64,abc" } }
      },
      version: 2
    )

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("chat", "repository", "slug")).to eq("acme/widgets")
    expect(body.dig("chat", "cumulative_input_tokens")).to eq(12_400)
    expect(body.dig("chat", "turn_in_flight")).to eq(false)
    expect(body.dig("chat", "agent_busy")).to eq(false)
    expect(body.dig("chat", "turn_retry_state")).to be_nil
    expect(body["chat_available"]).to eq(true)
    expect(body["chat_provider_display_name"]).to eq("Codex Chat")
    expect(body).not_to include("turn_in_flight", "agent_busy", "agent_activity", "turn_retry_state")
    expect(body["chat_shell_command_in_flight"]).to be_nil
    expect(body["bookmarks"]).to eq([])
    expect(body["agent_questions"]).to contain_exactly(include(
      "id" => question.id,
      "chat_scoped_event_id" => nil,
      "questions" => [ { "question" => "Which path?", "options" => [ "Fast", "Careful" ], "multiple" => false } ],
      "app_answer_path" => "/api/v1/app/chats/#{chat.id}/agent_questions/#{question.id}/answer"
    ))
    expect(body["recent_chats"]).to eq([])
    expect(body["recent_chats"].to_s).not_to include("Foreign chat")
    expect(body["messages"]).to contain_exactly(include(
      "type" => "message",
      "id" => message.id,
      "role" => "assistant",
      "tool_name" => nil,
      "content" => {},
      "text" => "Discuss **aqueducts**."
    ))
    expect(body["messages"].first).not_to have_key("html")
    expect(body["messages"].first).not_to have_key("bookmark_path")
    expect(body["documents_in_scope"]).to eq([])
    expect(body).not_to have_key("attachment_results")
    expect(body).not_to have_key("attachment_groups")
    expect(body).not_to have_key("whiteboard")
    expect(body["paths"]).not_to include(
      "app_messages_path", "app_message_path", "app_rename_path", "app_clear_path",
      "app_enqueue_message_path", "app_retry_turn_path", "app_scratchpad_reorder_path",
      "app_speech_to_text_batch_path", "app_speech_to_text_stream_path"
    )
    expect(body.dig("paths", "app_attachments_path")).to be_nil
    expect(body.dig("paths", "app_context_path")).to be_nil
    expect(body.dig("paths", "app_whiteboard_path")).to eq("/api/v1/app/chats/#{chat.id}/whiteboard")
    expect(body["queued_messages"]).to eq([])
    expect(body["paths"].keys).not_to include("chat_messages_path", "chat_attachments_path", "chat_whiteboard_path")

    get "/api/v1/app/chats/#{chat.id}", params: { include_whiteboard: true, include_context: true }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["documents_in_scope"]).to contain_exactly(include("title" => document.title, "repository_slug" => "acme/widgets"))
    expect(body.dig("whiteboard", "loaded")).to eq(true)
    expect(body.dig("whiteboard", "version")).to eq(2)
    expect(body.dig("whiteboard", "elements", 0, "id")).to eq("box-1")
    expect(body.dig("whiteboard", "appState")).to eq("viewBackgroundColor" => "#ffffff")
    expect(body.dig("whiteboard", "files", "file-1", "dataURL")).to eq("data:image/png;base64,abc")
  end

  it "reports credential availability for the chat's pinned provider" do
    chat = ChatSession.create!(user: user, repository: repository, chat_provider: "codex")
    sign_in_as(user)

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "chat_available" => false,
      "chat_provider_display_name" => "Codex"
    )
  end

  it "reports a group chat as available to a participant when its owner configured the pinned provider" do
    owner = Factories.user(chat_provider: "codex", codex_api_key: "sk-owner")
    participant = Factories.user(chat_provider: "claude", claude_oauth_token: nil)
    chat = ChatSession.create!(user: owner, conversation_kind: "group", chat_provider: "codex")
    chat.chat_participants.create!(user: participant, role: "member")
    sign_in_as(participant)

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "chat_available" => true,
      "chat_provider_display_name" => "Codex"
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "@syrus, please help" } }
    }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))
    expect(response).to have_http_status(:ok)
  end

  describe "POST /api/v1/app/chats/:id/retry_turn" do
    it "performs a scheduled retry immediately and returns the refreshed chat payload" do
      sign_in_as(user)
      chat, message, attempt = create_chat_turn_retry(user: user)
      user_message_count = chat.messages.where(role: "user", content: message.content).count
      retry_status_count = chat.messages.where(role: "system").count { |chat_message| chat_message.content["source"] == "chat_turn_retry" }

      expect {
        post "/api/v1/app/chats/#{chat.id}/retry_turn"
      }.to have_enqueued_job(ChatTurnJob).with(chat.id, message.id).on_queue("chat")

      expect(response).to have_http_status(:ok)
      expect(chat.messages.where(role: "user", content: message.content).count).to eq(user_message_count)
      expect(chat.messages.where(role: "system").count { |chat_message| chat_message.content["source"] == "chat_turn_retry" }).to eq(retry_status_count + 1)
      status_message = attempt.reload.retry_message
      expect(attempt.performed_at).to be_present
      expect(status_message).to have_attributes(
        chat_session: chat,
        role: "system",
        content: hash_including(
          "text" => "Retrying the previous assistant turn now.",
          "source" => "chat_turn_retry",
          "root_user_message_id" => message.id,
          "user_message_id" => message.id,
          "attempt_number" => 1
        )
      )
      expect(parse_body).not_to have_key("messages")
      expect(parse_body["message"]).to eq("Chat turn retry started.")
      expect(parse_body.dig("chat", "turn_retry_state")).to be_nil
    end

    it "returns unprocessable when no active retry is scheduled" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, turn_in_flight: true)

      expect {
        post "/api/v1/app/chats/#{chat.id}/retry_turn"
      }.not_to have_enqueued_job(ChatTurnJob)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("retry_unavailable")
    end

    it "does not expose another user's chat retry" do
      sign_in_as(Factories.user)
      chat, _message, _attempt = create_chat_turn_retry(user: user)

      post "/api/v1/app/chats/#{chat.id}/retry_turn"

      expect(response).to have_http_status(:not_found)
    end

    it "returns conflict when a live agent process is already active for the turn" do
      sign_in_as(user)
      chat, _message, attempt = create_chat_turn_retry(user: user)
      SpawnedProcess.create!(
        kind: "agent",
        command: "claude --print",
        workdir: chat.workspace_root.to_s,
        hostname: "worker-1",
        started_at: 1.minute.ago,
        pid: 1234,
        chat_session: chat,
        resource_attribution: { "chat_turn_message_id" => chat.current_turn_message_id }
      )

      expect {
        post "/api/v1/app/chats/#{chat.id}/retry_turn"
      }.not_to have_enqueued_job(ChatTurnJob)

      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "code")).to eq("retry_unavailable")
      expect(attempt.reload.skipped_reason).to eq("chat turn became active before retry")
    end

    it "returns conflict when a pending ChatTurnJob already exists for the turn" do
      ensure_solid_queue_test_tables!
      clear_solid_queue_test_tables!
      sign_in_as(user)
      chat, message, attempt = create_chat_turn_retry(user: user)
      queue_job = SolidQueue::Job.create!(
        class_name: "ChatTurnJob",
        queue_name: "chat",
        priority: 0,
        arguments: { "arguments" => [ chat.id, message.id ] },
        created_at: 1.minute.ago,
        updated_at: 1.minute.ago
      )
      SolidQueue::ReadyExecution.create!(job: queue_job, queue_name: "chat", priority: 0, created_at: 1.minute.ago)

      expect {
        post "/api/v1/app/chats/#{chat.id}/retry_turn"
      }.not_to have_enqueued_job(ChatTurnJob)

      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "code")).to eq("retry_unavailable")
      expect(attempt.reload.skipped_reason).to eq("chat turn became active before retry")
    ensure
      clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
    end

    it "returns conflict when the turn moved to a newer user message" do
      sign_in_as(user)
      chat, _message, attempt = create_chat_turn_retry(user: user)
      newer_message = chat.messages.create!(
        role: "user",
        content: { "text" => "A newer turn took over." },
        sender_user_id: user.id,
        skip_turn_trigger: true
      )
      chat.begin_turn_for!(newer_message)

      expect {
        post "/api/v1/app/chats/#{chat.id}/retry_turn"
      }.not_to have_enqueued_job(ChatTurnJob)

      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "code")).to eq("retry_unavailable")
      expect(attempt.reload.skipped_reason).to eq("chat turn moved to a newer user message")
    end
  end

  it "includes the running shell command in the payload for a Coding Mode chat (composer remount fix)" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, mode: "coding", last_message_at: Time.current)
    command = chat.chat_shell_commands.create!(user: user, command: "ls -la", started_at: Time.current)

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["chat_shell_command_in_flight"]).to eq(
      "id" => command.id,
      "chat_session_id" => chat.id,
      "command" => "ls -la",
      "output" => nil,
      "outcome" => nil,
      "exit_status" => nil,
      "started_at" => command.started_at.iso8601,
      "finished_at" => nil,
      "running" => true,
      "cancellable" => false
    )
  end

  it "includes the running shell command in the payload for a Local Mode chat" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, mode: "local", last_message_at: Time.current)
    command = chat.chat_shell_commands.create!(user: user, command: "npm test", started_at: Time.current)

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["chat_shell_command_in_flight"]).to eq(
      "id" => command.id,
      "chat_session_id" => chat.id,
      "command" => "npm test",
      "output" => nil,
      "outcome" => nil,
      "exit_status" => nil,
      "started_at" => command.started_at.iso8601,
      "finished_at" => nil,
      "running" => true,
      "cancellable" => false
    )
  end

  it "omits the shell command field once it has finished" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, mode: "coding", last_message_at: Time.current)
    chat.chat_shell_commands.create!(user: user, command: "ls -la", started_at: 1.minute.ago, finished_at: Time.current, outcome: "succeeded")

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["chat_shell_command_in_flight"]).to be_nil
  end

  it "skips malformed persisted agent questions when loading a chat" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Malformed question chat", last_message_at: Time.current)
    question = chat.agent_questions.build(questions: nil, asked_at: Time.current)
    question.save!(validate: false)

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["agent_questions"]).to eq([])
  end

  it "does not expose the removed manual chat context endpoint" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)

    get "/api/v1/app/chats/#{chat.id}/context", params: { attachment_type: "Document", attachment_query: "Launch" }

    expect(response).to have_http_status(:not_found)
  end

  it "reports speech-to-text disabled by default" do
    sign_in_as(user)
    stub_no_chat_speech_to_text_backend!

    get "/api/v1/app/bootstrap"

    expect(parse_body.dig("chat_capabilities", "speech_to_text")).to eq(
      "enabled" => false,
      "backend" => {
        "configured" => false,
        "unavailable_reason" => "feature_disabled"
      },
      "modes" => {
        "backend_streaming" => { "available" => false, "unavailable_reason" => "feature_disabled" },
        "backend_batch" => { "available" => false, "unavailable_reason" => "feature_disabled" },
        "browser" => { "available" => false }
      }
    )
  end

  it "reports browser speech-to-text fallback when the labs flag is on without backend config" do
    sign_in_as(user)
    Feature.find_or_create_by!(slug: "chat_speech_to_text") do |feature|
      feature.category = "Labs"
      feature.name = "Chat speech-to-text"
    end.update!(enabled: true)
    stub_no_chat_speech_to_text_backend!

    get "/api/v1/app/bootstrap"

    expect(parse_body.dig("chat_capabilities", "speech_to_text")).to eq(
      "enabled" => true,
      "backend" => {
        "configured" => false,
        "unavailable_reason" => "provider_unset"
      },
      "modes" => {
        "backend_streaming" => { "available" => false, "unavailable_reason" => "provider_unset" },
        "backend_batch" => { "available" => false, "unavailable_reason" => "provider_unset" },
        "browser" => { "available" => true }
      }
    )
  end

  it "reports backend speech-to-text modes without leaking runtime config values" do
    sign_in_as(user)
    Feature.find_or_create_by!(slug: "chat_speech_to_text") do |feature|
      feature.category = "Labs"
      feature.name = "Chat speech-to-text"
    end.update!(enabled: true)
    provider = Class.new(ChatSpeechToText::Providers::Base) do
      def self.available? = true
      def self.provider_key = "test-batch"
      def self.build(user:) = new
      def batch? = true
      def api_key = "backend-secret"
    end
    Syrus::PluginRegistry.register_direct(:speech_to_text_provider, provider)

    get "/api/v1/app/bootstrap"

    expect(parse_body.dig("chat_capabilities", "speech_to_text", "modes")).to eq(
      "backend_streaming" => { "available" => false, "unavailable_reason" => "provider_streaming_unavailable" },
      "backend_batch" => { "available" => true },
      "browser" => { "available" => true }
    )
    expect(parse_body.dig("chat_capabilities", "speech_to_text", "backend")).to eq("configured" => true)
    expect(response.body).not_to include("backend-secret")
  end

  it "includes walkthrough videos in the payload for the media panel" do
    sign_in_as(user)
    PluginRecord.find_or_create_by!(name: "video_walkthroughs").update!(enabled: true, disableable: true)
    chat = ChatSession.create!(user: user)
    walkthrough = chat.video_walkthroughs.create!(
      user: user, content_type: "video/mp4", byte_size: 12, duration_seconds: 90,
      title: "Checkout run", state: "analyzed"
    ) { |w| w.file.attach(io: StringIO.new("mp4"), filename: "w.mp4", content_type: "video/mp4") }

    get "/api/v1/app/chats/#{chat.id}"

    entry = parse_body["video_walkthroughs"].find { |row| row["id"] == walkthrough.id }
    expect(entry).to include(
      "title" => "Checkout run", "state" => "analyzed", "duration_seconds" => 90, "has_video" => true
    )
  end

  it "includes the chat mode in the payload (nil when not set)" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user)

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body.dig("chat", "mode")).to be_nil
  end

  it "reports coding_mode_enabled false by default" do
    Feature.where(slug: "coding_mode").delete_all
    Feature.clear_enabled_cache!
    sign_in_as(user)
    get "/api/v1/app/bootstrap"

    expect(parse_body.dig("chat_capabilities", "coding_mode_enabled")).to eq(false)
  end

  it "reports coding_mode_enabled true when the labs flag is on" do
    sign_in_as(user)
    feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
      record.category = "Labs"
      record.name = "Coding Mode"
    end
    feature.update!(enabled: true)

    get "/api/v1/app/bootstrap"

    expect(parse_body.dig("chat_capabilities", "coding_mode_enabled")).to eq(true)
  end

  describe "PATCH /api/v1/app/chats/:id (mode)" do
    def enable_coding_mode!(enabled: true)
      feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
        record.category = "Labs"
        record.name = "Coding Mode"
      end
      feature.update!(enabled: enabled)
    end

    it "switches mode to coding when the feature flag is on" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      enable_coding_mode!

      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "coding" } }

      expect(response).to have_http_status(:ok)
      expect(chat.reload.mode).to eq("coding")
      expect(parse_body.dig("chat", "mode")).to eq("coding")
    end

    it "switches mode back to planning" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, mode: "coding")
      enable_coding_mode!

      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "planning" } }

      expect(response).to have_http_status(:ok)
      expect(chat.reload.mode).to eq("planning")
      expect(parse_body.dig("chat", "mode")).to eq("planning")
    end

    it "rejects mode changes when coding_mode feature flag is off" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      enable_coding_mode!(enabled: false)

      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "coding" } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("feature_disabled")
      expect(chat.reload.mode).to be_nil
    end

    it "localizes feature errors in German without changing the machine code" do
      user.update!(locale: "de")
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      enable_coding_mode!(enabled: false)

      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "coding" } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("feature_disabled")
      expect(parse_body.dig("error", "message")).to eq("Coding Mode ist auf dieser Instanz nicht aktiviert.")
    end

    it "rejects unknown mode values" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      enable_coding_mode!

      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "turbo" } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
    end

    it "localizes interpolated validation errors in Latin without changing the machine code" do
      user.update!(locale: "la")
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      enable_coding_mode!

      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "turbo" } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
      expect(parse_body.dig("error", "message")).to eq("Modus invalidus est. Unus ex his esse debet: planning, coding, local.")
    end

    it "does not allow another user to change the mode" do
      sign_in_as(Factories.user)
      chat = ChatSession.create!(user: user, repository: repository)
      enable_coding_mode!

      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { mode: "coding" } }

      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "GET /api/v1/app/chats/:id (coding checkout fields)" do
    def enable_coding_mode!(enabled: true)
      feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
        record.category = "Labs"
        record.name = "Coding Mode"
      end
      feature.update!(enabled: enabled)
    end

    it "includes coding_checkout_uncommitted false by default in chat JSON" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)

      get "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("chat", "coding_checkout_uncommitted")).to eq(false)
      expect(parse_body.dig("chat", "coding_checkout_branch")).to be_nil
    end

    it "reflects coding_checkout_uncommitted true when the session has uncommitted changes" do
      sign_in_as(user)
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        coding_checkout_branch: "syrus-chat-99",
        coding_checkout_uncommitted: true
      )

      get "/api/v1/app/chats/#{chat.id}"

      expect(parse_body.dig("chat", "coding_checkout_uncommitted")).to eq(true)
      expect(parse_body.dig("chat", "coding_checkout_branch")).to eq("syrus-chat-99")
    end

    it "includes the attached coding Job in the chat payload" do
      sign_in_as(user)
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        mode: "coding",
        coding_checkout_branch: "syrus/job-1",
        coding_checkout_uncommitted: true
      )
      job = Factories.job_record(user: user, repository: repository, state: "implemented",
                                 branch_name: "syrus/job-1", pr_number: 10)
      job.update_columns(state: "coding", linked_chat_id: chat.id)
      enable_coding_mode!

      get "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body["attached_coding_job"]).to include(
        "id" => job.id,
        "slug" => job.slug,
        "title" => job.issue_title,
        "state" => "coding",
        "branch_name" => "syrus/job-1",
        "checkout_branch" => "syrus/job-1",
        "checkout_uncommitted" => true,
        "can_submit" => false,
        "can_cancel" => true,
        "app_path" => "/jobs/#{job.id}"
      )
    end

    it "does not expose a linked Job that is no longer in active coding takeover" do
      sign_in_as(user)
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        mode: "coding",
        coding_checkout_branch: nil,
        coding_checkout_uncommitted: false
      )
      job = Factories.job_record(user: user, repository: repository, state: "implemented",
                                 branch_name: "syrus/job-1", pr_number: 10)
      job.update_columns(linked_chat_id: chat.id)
      enable_coding_mode!

      get "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body["attached_coding_job"]).to be_nil
    end

    it "only marks the coding relay ready when address and token are present" do
      sign_in_as(user)
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        coding_checkout_branch: "syrus-chat-99",
        coding_relay_address: "127.0.0.1:9283"
      )

      get "/api/v1/app/chats/#{chat.id}"

      expect(parse_body.dig("chat", "coding_relay_ready")).to eq(false)

      chat.update!(coding_relay_token: "test-relay-token")

      get "/api/v1/app/chats/#{chat.id}"

      expect(parse_body.dig("chat", "coding_relay_ready")).to eq(true)
    end

    # The coding paths are a template over the chat id, so the client builds
    # them and the payload does not repeat them. Serving them again would make
    # two sources of truth for the same URL.
    it "leaves the derivable coding paths out of the response path map" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)

      get "/api/v1/app/chats/#{chat.id}"

      expect(parse_body.fetch("paths")).not_to include(
        "app_cancel_coding_checkout_path",
        "app_create_coding_handoff_path"
      )
      expect(parse_body.fetch("paths")).to be_present
    end
  end

  describe "POST /api/v1/app/chats/:id/coding_handoff" do
    def enable_coding_mode!(enabled: true)
      feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
        record.category = "Labs"
        record.name = "Coding Mode"
      end
      feature.update!(enabled: enabled)
    end

    it "creates a complete_implement_step pending action for the attached coding Job" do
      sign_in_as(user)
      enable_coding_mode!
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        mode: "coding",
        coding_checkout_branch: "syrus/job-1",
        coding_checkout_uncommitted: false
      )
      job = Factories.job_record(user: user, repository: repository, state: "implemented",
                                 branch_name: "syrus/job-1", pr_number: nil)
      job.update_columns(state: "coding", linked_chat_id: chat.id)

      expect {
        post "/api/v1/app/chats/#{chat.id}/coding_handoff"
      }.to change(ChatPendingAction, :count).by(1)

      expect(response).to have_http_status(:ok)
      action = chat.pending_actions.last
      expect(action).to have_attributes(action: "complete_implement_step", state: "pending", requested_by: "operator")
      expect(action.payload).to eq("job_id" => job.id, "branch_name" => "syrus/job-1")
      expect(parse_body["pending_actions"]).to contain_exactly(include(
        "id" => action.id,
        "label" => "Hand off #{job.slug}",
        "detail" => "Branch: syrus/job-1"
      ))
    end

    it "rejects submit while the attached checkout has uncommitted work" do
      sign_in_as(user)
      enable_coding_mode!
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        mode: "coding",
        coding_checkout_branch: "syrus/job-1",
        coding_checkout_uncommitted: true
      )
      job = Factories.job_record(user: user, repository: repository, state: "implemented",
                                 branch_name: "syrus/job-1", pr_number: 10)
      job.update_columns(state: "coding", linked_chat_id: chat.id)

      expect {
        post "/api/v1/app/chats/#{chat.id}/coding_handoff"
      }.not_to change(ChatPendingAction, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.coding_checkout_dirty"))
    end
  end

  describe "GET /api/v1/app/chats/:id (media tab visibility counts)" do
    it "reports zero whiteboard_snapshot_count and typed_artifact_count for a chat with no media" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)

      get "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("chat", "whiteboard_snapshot_count")).to eq(0)
      expect(parse_body.dig("chat", "typed_artifact_count")).to eq(0)
      expect(parse_body.dig("chat", "chat_image_count")).to eq(0)
      expect(parse_body.dig("chat", "has_chat_images")).to eq(false)
    end

    it "counts whiteboard snapshots and typed artifacts attached to the chat" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      Whiteboard::Snapshot.create!(
        chat_session: chat,
        name: "Arch diagram",
        scene_json: { "elements" => [ { "id" => "e1", "type" => "rectangle" } ], "appState" => {} },
        snapshot_kind: "manual",
        element_count: 1
      )
      chat.set_artifact!("typed_artifacts", [
        { "type" => "rails_schema_erd", "title" => "Schema ERD", "created_at" => Time.current.iso8601, "payload" => {} }
      ])

      get "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("chat", "whiteboard_snapshot_count")).to eq(1)
      expect(parse_body.dig("chat", "typed_artifact_count")).to eq(1)
    end

    it "reports has_chat_images true for an image attachment from anywhere in the chat's full history, not just the loaded message window" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      stored = create_stored_attachment(chat, name: "old.png", mime_type: "image/png", bytes: "png-bytes")
      chat.messages.create!(
        role: "user",
        content: { "text" => "Old screenshot.", "attachments" => [ { "id" => stored.id } ] }
      )
      # Enough newer text messages to push the image attachment outside the
      # payload's paginated message window -- the regression this guards
      # against is the sidebar Media tab hiding old media that scrolled out of
      # the loaded tail. Each one is its own row, so the row target is the
      # bound to clear.
      (ChatMessageWindow::ROW_TARGET + 5).times { |n| chat.messages.create!(role: "user", content: { "text" => "note #{n}" }) }

      get "/api/v1/app/chats/#{chat.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("chat", "has_chat_images")).to eq(true)
      expect(parse_body.dig("chat", "chat_image_count")).to eq(1)
    end
  end

  describe "DELETE /api/v1/app/chats/:id/coding_checkout" do
    def enable_coding_mode!(enabled: true)
      feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
        record.category = "Labs"
        record.name = "Coding Mode"
      end
      feature.update!(enabled: enabled)
    end

    it "cancels the coding checkout and returns updated chat JSON" do
      sign_in_as(user)
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        mode: "coding",
        coding_checkout_branch: "syrus-chat-#{SecureRandom.hex(4)}",
        coding_checkout_uncommitted: true
      )
      enable_coding_mode!

      delete "/api/v1/app/chats/#{chat.id}/coding_checkout"

      expect(response).to have_http_status(:ok)
      expect(chat.reload).to have_attributes(coding_checkout_branch: nil, coding_checkout_uncommitted: false)
      chat_json = parse_body["chat"]
      expect(chat_json).to include("id" => chat.id)
    end

    it "discards checkout and releases a taken-over coding Job together" do
      sign_in_as(user)
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        mode: "coding",
        coding_checkout_branch: "syrus/job-1",
        coding_checkout_uncommitted: true
      )
      job = Factories.job_record(user: user, repository: repository, state: "implemented",
                                 branch_name: "syrus/job-1", pr_number: 10)
      job.update_columns(state: "coding", linked_chat_id: chat.id)
      enable_coding_mode!

      delete "/api/v1/app/chats/#{chat.id}/coding_checkout"

      expect(response).to have_http_status(:ok)
      expect(chat.reload).to have_attributes(coding_checkout_branch: nil, coding_checkout_uncommitted: false)
      expect(job.reload).to be_implemented
      expect(job.linked_chat_id).to be_nil
    end

    it "cancels stale pending handoff actions when detaching the coding Job" do
      sign_in_as(user)
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        mode: "coding",
        coding_checkout_branch: "syrus/job-1",
        coding_checkout_uncommitted: false
      )
      job = Factories.job_record(user: user, repository: repository, state: "implemented",
                                 branch_name: "syrus/job-1", pr_number: 10)
      job.update_columns(state: "coding", linked_chat_id: chat.id)
      action = chat.pending_actions.create!(
        action: "complete_implement_step",
        state: "pending",
        payload: { "job_id" => job.id },
        requested_by: "operator"
      )
      enable_coding_mode!

      delete "/api/v1/app/chats/#{chat.id}/coding_checkout"

      expect(response).to have_http_status(:ok)
      expect(action.reload).to be_cancelled
      expect(job.reload).to be_implemented
      # The cancellation's durable outcome message retires the card.
      expect(parse_body["pending_actions"]).to be_empty
      expect(parse_body["attached_coding_job"]).to be_nil
    end

    it "404s when the coding_mode feature flag is off" do
      sign_in_as(user)
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        coding_checkout_branch: "syrus-chat-off",
        coding_checkout_uncommitted: true
      )
      enable_coding_mode!(enabled: false)

      delete "/api/v1/app/chats/#{chat.id}/coding_checkout"

      expect(response).to have_http_status(:not_found)
    end

    it "404s when the chat has no attached repository" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, coding_checkout_branch: "syrus-chat-norepo")
      enable_coding_mode!

      delete "/api/v1/app/chats/#{chat.id}/coding_checkout"

      expect(response).to have_http_status(:not_found)
    end

    it "404s when no coding branch is set" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      enable_coding_mode!

      delete "/api/v1/app/chats/#{chat.id}/coding_checkout"

      expect(response).to have_http_status(:not_found)
    end

    it "does not let another user cancel the coding checkout" do
      sign_in_as(Factories.user)
      chat = ChatSession.create!(
        user: user,
        repository: repository,
        coding_checkout_branch: "syrus-chat-other"
      )
      enable_coding_mode!

      delete "/api/v1/app/chats/#{chat.id}/coding_checkout"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /api/v1/app/chats/:id/coding_files" do
    def enable_coding_mode!(enabled: true)
      feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
        record.category = "Labs"
        record.name = "Coding Mode"
      end
      feature.update!(enabled: enabled)
    end

    it "returns the file tree proxied from the coding relay" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, mode: "coding",
        coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283",
        coding_relay_token: "test-relay-token")
      enable_coding_mode!
      stub_request(:get, "http://127.0.0.1:9283/workspace/files")
        .with(query: hash_including("session_id" => chat.id.to_s),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { files: [ "README.md", "app/models/user.rb" ], checkout_branch: "syrus-chat-42" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_files"

      expect(response).to have_http_status(:ok)
      expect(parse_body["files"]).to eq([ "README.md", "app/models/user.rb" ])
      expect(parse_body["checkout_branch"]).to eq("syrus-chat-42")
    end

    it "returns not modified when a coding file-tree ETag still matches" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, mode: "coding",
        coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283",
        coding_relay_token: "test-relay-token")
      enable_coding_mode!
      stub_request(:get, "http://127.0.0.1:9283/workspace/files")
        .with(query: hash_including("session_id" => chat.id.to_s))
        .to_return(status: 200, body: { files: [ "README.md" ], checkout_branch: "syrus-chat-42" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_files"
      etag = response.headers.fetch("ETag")
      get "/api/v1/app/chats/#{chat.id}/coding_files", headers: { "If-None-Match" => etag }

      expect(response).to have_http_status(:not_modified)
    end

    it "forwards ref to the coding relay" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, mode: "coding",
        coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283",
        coding_relay_token: "test-relay-token")
      enable_coding_mode!
      sha = "d" * 40
      stub_request(:get, "http://127.0.0.1:9283/workspace/files")
        .with(query: hash_including("session_id" => chat.id.to_s, "ref" => sha),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { files: [ "README.md" ], checkout_branch: "syrus-chat-42" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_files", params: { ref: sha }

      expect(response).to have_http_status(:ok)
      expect(parse_body["files"]).to eq([ "README.md" ])
    end

    it "returns the file tree for a planning-mode chat with an attached repository, even when the coding_mode feature flag is off" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283",
        coding_relay_token: "test-relay-token")
      enable_coding_mode!(enabled: false)
      stub_request(:get, "http://127.0.0.1:9283/workspace/files")
        .with(query: hash_including("session_id" => chat.id.to_s),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { files: [ "README.md" ], checkout_branch: nil }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_files"

      expect(response).to have_http_status(:ok)
      expect(parse_body["files"]).to eq([ "README.md" ])
    end

    it "404s when no repository is attached" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, coding_checkout_branch: "syrus-chat-norepo")
      enable_coding_mode!

      get "/api/v1/app/chats/#{chat.id}/coding_files"

      expect(response).to have_http_status(:not_found)
    end

    it "returns 503 and queues a relay refresh when no checkout has been established yet, coding branch or not" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      enable_coding_mode!

      expect {
        get "/api/v1/app/chats/#{chat.id}/coding_files"
      }.to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).on_queue("chat")

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "code")).to eq("relay_unavailable")
    end

    it "404s when another user's chat is requested" do
      sign_in_as(Factories.user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42")
      enable_coding_mode!

      get "/api/v1/app/chats/#{chat.id}/coding_files"

      expect(response).to have_http_status(:not_found)
    end

    it "returns 503 and queues a relay refresh when relay address is blank" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42")
      enable_coding_mode!

      expect {
        get "/api/v1/app/chats/#{chat.id}/coding_files"
      }.to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).on_queue("chat")

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "code")).to eq("relay_unavailable")
      expect(parse_body.dig("error", "retry_after")).to eq(30)
      expect(response.headers["Retry-After"]).to eq("30")
    end

    it "returns 503, clears stale credentials, and queues a refresh when the relay connection is refused" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!
      stub_request(:get, "http://127.0.0.1:9283/workspace/files")
        .with(query: hash_including("session_id" => chat.id.to_s))
        .to_raise(Errno::ECONNREFUSED)

      expect {
        get "/api/v1/app/chats/#{chat.id}/coding_files"
      }.to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).on_queue("chat")

      expect(response).to have_http_status(:service_unavailable)
      expect(chat.reload.coding_relay_address).to be_nil
      expect(chat.coding_relay_token).to be_nil
    end

    it "recovers a stale relay identity instead of treating it as a missing checkout" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "stale-token")
      enable_coding_mode!
      stub_request(:get, "http://127.0.0.1:9283/workspace/files")
        .with(query: hash_including("session_id" => chat.id.to_s))
        .to_return(status: 401, body: { error: "unauthorized" }.to_json)

      expect { get "/api/v1/app/chats/#{chat.id}/coding_files" }
        .to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).once

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "code")).to eq("relay_unavailable")
      expect(chat.reload.coding_relay_address).to be_nil
      expect(chat.coding_relay_token).to be_nil
    end

    it "returns 503 without clearing relay credentials when a live relay times out while responding" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!
      stub_request(:get, "http://127.0.0.1:9283/workspace/files")
        .with(query: hash_including("session_id" => chat.id.to_s))
        .to_raise(Net::ReadTimeout)

      get "/api/v1/app/chats/#{chat.id}/coding_files"

      expect(response).to have_http_status(:service_unavailable)
      expect(chat.reload.coding_relay_address).to eq("127.0.0.1:9283")
      expect(chat.coding_relay_token).to eq("test-relay-token")
    end

    it "queues the relay refresh on the worker's own resume queue when workspace_storage_key is set" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        workspace_storage_key: "worker-abc123")
      enable_coding_mode!

      expect {
        get "/api/v1/app/chats/#{chat.id}/coding_files"
      }.to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).on_queue("resume-worker-abc123")

      expect(response).to have_http_status(:service_unavailable)
    end

    it "throttles duplicate relay refresh jobs during the client backoff window" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42")
      enable_coding_mode!
      cache_store = ActiveSupport::Cache::MemoryStore.new
      allow(Rails).to receive(:cache).and_return(cache_store)

      expect {
        2.times { get "/api/v1/app/chats/#{chat.id}/coding_files" }
      }.to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).once

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "retry_after")).to eq(30)
    end

    it "does not enqueue another automatic attempt after bounded recovery fails" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_refresh_status: "failed", coding_relay_refresh_attempt: 1,
        coding_relay_refresh_failure: "connection refused")
      enable_coding_mode!

      expect { get "/api/v1/app/chats/#{chat.id}/coding_files" }.not_to have_enqueued_job(ChatCodingRelayRefreshJob)

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "recovery")).to include("status" => "failed", "attempt" => 1, "failed" => true)
    end

    it "allows an explicit retry after bounded recovery fails" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_refresh_status: "failed", coding_relay_refresh_attempt: 1,
        coding_relay_refresh_failure: "connection refused")
      enable_coding_mode!

      expect { post "/api/v1/app/chats/#{chat.id}/coding_relay_refresh" }
        .to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).once

      expect(response).to have_http_status(:accepted)
      expect(chat.reload.coding_relay_refresh_status).to eq("queued")
      expect(chat.coding_relay_refresh_failure).to be_nil
    end

    it "deduplicates repeated explicit retries from multiple clients" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_refresh_status: "failed", coding_relay_refresh_attempt: 1,
        coding_relay_refresh_failure: "connection refused")
      enable_coding_mode!
      cache_store = ActiveSupport::Cache::MemoryStore.new
      allow(Rails).to receive(:cache).and_return(cache_store)

      expect {
        2.times { post "/api/v1/app/chats/#{chat.id}/coding_relay_refresh" }
      }.to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).once

      expect(response).to have_http_status(:accepted)
      expect(chat.reload.coding_relay_refresh_status).to eq("queued")
    end

    # perform_later answers false, without raising, when the queue refuses the
    # job. The refresh was then recorded "queued" with nothing to run it, and
    # every later request returned early as already queued (F180).
    it "records a refused enqueue as failed instead of leaving the refresh queued" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_refresh_status: "failed", coding_relay_refresh_attempt: 1,
        coding_relay_refresh_failure: "connection refused")
      enable_coding_mode!
      allow(ChatCodingRelayRefreshJob).to receive(:perform_later).and_return(false)

      post "/api/v1/app/chats/#{chat.id}/coding_relay_refresh"

      expect(response).to have_http_status(:service_unavailable)
      expect(chat.reload.coding_relay_refresh_status).to eq("failed")
    end

    # A worker killed mid-refresh never records an outcome, so the status
    # stayed "running" and every later request returned early (F180). A
    # queued or running refresh older than the lease is treated as dead.
    it "retries a refresh whose queued or running status outlived its lease" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_refresh_status: "running", coding_relay_refresh_attempt: 1,
        coding_relay_refresh_started_at: (ChatCodingRelayRefreshJob::STATUS_LEASE + 1.minute).ago)
      enable_coding_mode!

      expect { post "/api/v1/app/chats/#{chat.id}/coding_relay_refresh" }
        .to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).once
      expect(chat.reload.coding_relay_refresh_status).to eq("queued")
    end

    it "records enqueue failure and allows a later explicit retry" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_refresh_status: "failed", coding_relay_refresh_attempt: 1,
        coding_relay_refresh_failure: "connection refused")
      enable_coding_mode!
      cache_store = ActiveSupport::Cache::MemoryStore.new
      allow(Rails).to receive(:cache).and_return(cache_store)
      allow(ChatCodingRelayRefreshJob).to receive(:perform_later).and_raise(StandardError, "queue offline")

      post "/api/v1/app/chats/#{chat.id}/coding_relay_refresh"

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "recovery")).to include("status" => "failed", "attempt" => 2, "failed" => true)
      expect(chat.reload.coding_relay_refresh_failure).to include("queue offline")
      expect(cache_store.exist?(ChatCodingRelayRefreshJob.refresh_lock_key(chat.id))).to be(false)

      allow(ChatCodingRelayRefreshJob).to receive(:perform_later).and_call_original
      expect { post "/api/v1/app/chats/#{chat.id}/coding_relay_refresh" }
        .to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).once

      expect(response).to have_http_status(:accepted)
      expect(chat.reload.coding_relay_refresh_status).to eq("queued")
    end
  end

  describe "GET /api/v1/app/chats/:id/coding_file" do
    def enable_coding_mode!(enabled: true)
      feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
        record.category = "Labs"
        record.name = "Coding Mode"
      end
      feature.update!(enabled: enabled)
    end

    it "returns file content proxied from the coding relay" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "README.md"),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { content: "# Widgets\n", binary: false, too_large: false, path: "README.md" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_file", params: { path: "README.md" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["content"]).to eq("# Widgets\n")
      expect(parse_body["binary"]).to eq(false)
      expect(parse_body["path"]).to eq("README.md")
    end

    it "forwards ref to the coding relay" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!
      sha = "a" * 40
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "README.md", "ref" => sha),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { content: "# Old Widgets\n", binary: false, too_large: false, path: "README.md" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_file", params: { path: "README.md", ref: sha }

      expect(response).to have_http_status(:ok)
      expect(parse_body["content"]).to eq("# Old Widgets\n")
    end

    it "returns 422 when path parameter is missing" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42")
      enable_coding_mode!

      get "/api/v1/app/chats/#{chat.id}/coding_file"

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "returns 503 and queues a relay refresh when relay address is blank" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42")
      enable_coding_mode!

      expect {
        get "/api/v1/app/chats/#{chat.id}/coding_file", params: { path: "missing.rb" }
      }.to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).on_queue("chat")

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "code")).to eq("relay_unavailable")
      expect(parse_body.dig("error", "retry_after")).to eq(30)
      expect(response.headers["Retry-After"]).to eq("30")
    end

    it "returns 503, clears stale credentials, and queues a refresh when the relay connection is refused" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s))
        .to_raise(Errno::ECONNREFUSED)

      expect {
        get "/api/v1/app/chats/#{chat.id}/coding_file", params: { path: "missing.rb" }
      }.to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).on_queue("chat")

      expect(response).to have_http_status(:service_unavailable)
      expect(chat.reload.coding_relay_address).to be_nil
      expect(chat.coding_relay_token).to be_nil
    end

    it "returns file content for a planning-mode chat with an attached repository, even when the coding_mode feature flag is off" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!(enabled: false)
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "README.md"),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { content: "# Widgets\n", binary: false, too_large: false, path: "README.md" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_file", params: { path: "README.md" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["content"]).to eq("# Widgets\n")
    end

    it "404s when no repository is attached" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user)
      enable_coding_mode!

      get "/api/v1/app/chats/#{chat.id}/coding_file", params: { path: "README.md" }

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /api/v1/app/chats/:id/coding_file_preview" do
    let(:preview_chat) do
      ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
    end

    def stub_preview_relay(path, bytes:, status: 200)
      body = status == 200 ? { content_base64: Base64.strict_encode64(bytes) }.to_json : {}.to_json
      stub_request(:get, "http://127.0.0.1:9283/workspace/file-preview")
        .with(query: hash_including("session_id" => preview_chat.id.to_s, "path" => path),
          headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: status, body: body)
    end

    it "requires authentication" do
      get "/api/v1/app/chats/#{preview_chat.id}/coding_file_preview", params: { path: "logo.png" }

      expect(response).to have_http_status(:unauthorized)
    end

    it "serves allowlisted inspected bytes with exact security headers" do
      sign_in_as(user)
      png = "\x89PNG\r\n\x1A\nimage".b
      stub_preview_relay("logo.png", bytes: png)

      get "/api/v1/app/chats/#{preview_chat.id}/coding_file_preview", params: { path: "logo.png" }

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("image/png")
      expect(response.body.b).to eq(png)
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.headers["Content-Security-Policy"]).to include("sandbox", "default-src 'none'")
    end

    it "uses the native scriptless viewer policy for PDFs" do
      sign_in_as(user)
      stub_preview_relay("manual.pdf", bytes: "%PDF-1.7 preview".b)

      get "/api/v1/app/chats/#{preview_chat.id}/coding_file_preview", params: { path: "manual.pdf" }

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/pdf")
      expect(response.headers["Content-Security-Policy"]).to eq("default-src 'none'; script-src 'none'; object-src 'none'")
    end

    it "preserves oversized and relay failure responses" do
      sign_in_as(user)
      stub_preview_relay("large.png", bytes: "", status: 413)

      get "/api/v1/app/chats/#{preview_chat.id}/coding_file_preview", params: { path: "large.png" }

      expect(response).to have_http_status(:content_too_large)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.coding_file_preview_too_large"))

      stub_preview_relay("logo.png", bytes: "", status: 500)
      get "/api/v1/app/chats/#{preview_chat.id}/coding_file_preview", params: { path: "logo.png" }

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "code")).to eq("relay_unavailable")
    end

    it "forwards the ref and rejects unsupported bytes despite a renderable extension" do
      sign_in_as(user)
      sha = "a" * 40
      stub_request(:get, "http://127.0.0.1:9283/workspace/file-preview")
        .with(query: hash_including("session_id" => preview_chat.id.to_s, "path" => "hostile.png", "ref" => sha))
        .to_return(status: 200, body: { content_base64: Base64.strict_encode64("<html><script>alert(1)</script></html>") }.to_json)

      get "/api/v1/app/chats/#{preview_chat.id}/coding_file_preview", params: { path: "hostile.png", ref: sha }

      expect(response).to have_http_status(:unsupported_media_type)
    end

    it "rejects path traversal through the jailed relay read" do
      sign_in_as(user)
      stub_preview_relay("../secret.png", bytes: "", status: 404)

      get "/api/v1/app/chats/#{preview_chat.id}/coding_file_preview", params: { path: "../secret.png" }

      expect(response).to have_http_status(:not_found)
    end

    it "serves hostile SVG only as a sandboxed image resource" do
      sign_in_as(user)
      svg = '<svg xmlns="http://www.w3.org/2000/svg" onload="alert(1)"><script>alert(2)</script></svg>'
      stub_preview_relay("hostile.svg", bytes: svg)

      get "/api/v1/app/chats/#{preview_chat.id}/coding_file_preview", params: { path: "hostile.svg" }

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("image/svg+xml")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.headers["Content-Security-Policy"]).to start_with("sandbox")
    end

    it "keeps HTML raw-only even when its bytes identify as an allowlisted image" do
      sign_in_as(user)
      stub_preview_relay("hostile.html", bytes: '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>')

      get "/api/v1/app/chats/#{preview_chat.id}/coding_file_preview", params: { path: "hostile.html" }

      expect(response).to have_http_status(:unsupported_media_type)
    end
  end

  describe "GET /api/v1/app/chats/:id/source_file" do
    it "returns file content proxied from the relay for a planning chat with an attached repository" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "app/models/widget.rb"),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { content: "class Widget\nend\n", binary: false, too_large: false, path: "app/models/widget.rb" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/source_file", params: { path: "app/models/widget.rb" }

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include(
        "content" => "class Widget\nend\n",
        "binary" => false,
        "too_large" => false,
        "path" => "app/models/widget.rb"
      )
    end

    it "does not require Coding Mode or a coding checkout branch" do
      sign_in_as(user)
      Feature.find_or_create_by!(slug: "coding_mode") { |feature| feature.category = "Labs"; feature.name = "Coding Mode" }.update!(enabled: false)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "README.md"),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { content: "# Readme\n", binary: false, too_large: false, path: "README.md" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/source_file", params: { path: "README.md" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["content"]).to eq("# Readme\n")
    end

    it "rejects another user's chat" do
      sign_in_as(Factories.user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")

      get "/api/v1/app/chats/#{chat.id}/source_file", params: { path: "README.md" }

      expect(response).to have_http_status(:not_found)
    end

    it "returns 422 when path traversal is rejected by the relay" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "../../../etc/passwd"),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 422, body: { error: "Unprocessable Entity" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/source_file", params: { path: "../../../etc/passwd" }

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "surfaces binary and too-large relay responses without failing navigation" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "logo.png"),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { content: nil, binary: true, too_large: false, path: "logo.png" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/source_file", params: { path: "logo.png" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["binary"]).to eq(true)
    end

    it "returns 404 for missing files and 503 when the relay is unavailable" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "missing.rb"),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 404, body: { error: "Not Found" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/source_file", params: { path: "missing.rb" }
      expect(response).to have_http_status(:not_found)

      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "README.md"),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_raise(Errno::ECONNREFUSED)
      get "/api/v1/app/chats/#{chat.id}/source_file", params: { path: "README.md" }
      expect(response).to have_http_status(:service_unavailable)
    end

    it "401s when unauthenticated" do
      chat = ChatSession.create!(user: user, repository: repository)

      get "/api/v1/app/chats/#{chat.id}/source_file", params: { path: "README.md" }

      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "GET /api/v1/app/chats/:id/source_file/raw" do
    it "streams an immutable background conflict snapshot without a chat relay" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      ref = "a" * 40
      stub_repository_content(repository, ref:, files: { "SOUL.md" => "<<<<<<< background\n=======\nforeground\n>>>>>>> home\n" })

      get "/api/v1/app/chats/#{chat.id}/source_file/raw",
        params: { path: "SOUL.md", repository_id: repository.id, ref: ref }

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("<<<<<<< background", ">>>>>>> home")
    end

    it "streams text content from the relay as a raw response" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "README.md"))
        .to_return(status: 200, body: { content: "# Widgets\n", binary: false, too_large: false, path: "README.md" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/source_file/raw", params: { path: "README.md" }

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("text/plain")
      expect(response.body).to eq("# Widgets\n")
    end

    it "forwards an attached repository selection to the relay" do
      sign_in_as(user)
      workspace_repository = Factories.repository(user: user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      chat.chat_attachments.find_or_create_by!(attachable: workspace_repository)
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "SOUL.md", "repository_id" => repository.id.to_s))
        .to_return(status: 200, body: { content: "role: tester\n", binary: false, too_large: false, path: "SOUL.md" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/source_file/raw", params: { path: "SOUL.md", repository_id: repository.id }

      expect(response).to have_http_status(:ok)
      expect(response.body).to eq("role: tester\n")
    end

    it "does not inline binary or too-large files" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      stub_request(:get, "http://127.0.0.1:9283/workspace/file")
        .with(query: hash_including("session_id" => chat.id.to_s, "path" => "big.log"),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { content: nil, binary: false, too_large: true, size: 999_999, path: "big.log" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/source_file/raw", params: { path: "big.log" }

      expect(response).to have_http_status(:content_too_large)
      expect(response.body).to include("too large")
    end
  end

  describe "GET /*workspace_root/.syrus/chat-workspaces/:id/repositories/:owner/:repo/*path" do
    it "redirects leaked absolute workspace file links from the default Docker home through the authenticated raw source proxy" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        chat_provider: "claude",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")

      get "/home/rails/.syrus/chat-workspaces/#{chat.id}/repositories/#{repository.owner}/#{repository.name}/spec/services/main_health_changed_service_spec.rb:982"

      expect(response).to redirect_to(
        "/api/v1/app/chats/#{chat.id}/source_file/raw?path=spec%2Fservices%2Fmain_health_changed_service_spec.rb"
      )
    end

    it "rejects leaked workspace file links for another user's chat" do
      other_user = Factories.user
      sign_in_as(other_user)
      chat = ChatSession.create!(user: user, repository: repository,
        chat_provider: "claude",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")

      get "/syrus-home/.syrus/chat-workspaces/#{chat.id}/repositories/#{repository.owner}/#{repository.name}/README.md"

      expect(response).to have_http_status(:not_found)
    end

    it "rejects leaked workspace file links when the repository slug does not match the chat" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        chat_provider: "claude",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")

      get "/syrus-home/.syrus/chat-workspaces/#{chat.id}/repositories/other/repo/README.md"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /api/v1/app/chats/:id/coding_commits" do
    def enable_coding_mode!(enabled: true)
      feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
        record.category = "Labs"
        record.name = "Coding Mode"
      end
      feature.update!(enabled: enabled)
    end

    it "returns commits proxied from the coding relay" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!
      sha = "b" * 40
      stub_request(:get, "http://127.0.0.1:9283/workspace/commits")
        .with(query: hash_including("session_id" => chat.id.to_s),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { commits: [ { sha: sha, date: "2026-07-30 12:00:00 +0000", message: "Add widgets" } ] }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_commits"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("commits", 0, "sha")).to eq(sha)
      expect(parse_body.dig("commits", 0, "message")).to eq("Add widgets")
    end

    it "404s for a planning-mode chat when the coding_mode feature flag is off, unlike the read-only file actions" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!(enabled: false)

      get "/api/v1/app/chats/#{chat.id}/coding_commits"

      expect(response).to have_http_status(:not_found)
    end

    it "returns 503 and queues a relay refresh when relay address is blank" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42")
      enable_coding_mode!

      expect {
        get "/api/v1/app/chats/#{chat.id}/coding_commits"
      }.to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).on_queue("chat")

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "code")).to eq("relay_unavailable")
      expect(parse_body.dig("error", "retry_after")).to eq(30)
      expect(response.headers["Retry-After"]).to eq("30")
    end
  end

  describe "GET /api/v1/app/chats/:id/coding_diff" do
    def enable_coding_mode!(enabled: true)
      feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
        record.category = "Labs"
        record.name = "Coding Mode"
      end
      feature.update!(enabled: enabled)
    end

    it "returns cumulative diff proxied from the coding relay" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!
      stub_request(:get, "http://127.0.0.1:9283/workspace/diff")
        .with(query: hash_including("session_id" => chat.id.to_s),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { diff: "diff --git a/README.md\n+added line\n", mode: "cumulative", checkout_branch: "syrus-chat-42" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_diff"

      expect(response).to have_http_status(:ok)
      expect(parse_body["diff"]).to include("added line")
      expect(parse_body["mode"]).to eq("cumulative")
    end

    it "returns turn diff when mode=turn" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!
      stub_request(:get, "http://127.0.0.1:9283/workspace/diff")
        .with(query: hash_including("session_id" => chat.id.to_s, "mode" => "turn"),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { diff: "diff --git a/foo.rb\n+new line\n", mode: "turn", checkout_branch: "syrus-chat-42" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_diff", params: { mode: "turn" }

      expect(response).to have_http_status(:ok)
      expect(parse_body["diff"]).to include("new line")
      expect(parse_body["mode"]).to eq("turn")
    end

    it "forwards ref to the coding relay" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!
      sha = "c" * 40
      stub_request(:get, "http://127.0.0.1:9283/workspace/diff")
        .with(query: hash_including("session_id" => chat.id.to_s, "mode" => "cumulative", "ref" => sha),
              headers: { "Authorization" => "Bearer test-relay-token" })
        .to_return(status: 200, body: { diff: "diff --git a/README.md\n+old line\n", mode: "cumulative", checkout_branch: "syrus-chat-42" }.to_json)

      get "/api/v1/app/chats/#{chat.id}/coding_diff", params: { ref: sha }

      expect(response).to have_http_status(:ok)
      expect(parse_body["diff"]).to include("old line")
    end

    it "returns empty diff payload when no repository is attached" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user)
      enable_coding_mode!

      get "/api/v1/app/chats/#{chat.id}/coding_diff"

      expect(response).to have_http_status(:ok)
      expect(parse_body["diff"]).to eq("")
      expect(parse_body["checkout_branch"]).to be_nil
    end

    it "returns 503 and queues a relay refresh when relay address is blank" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42")
      enable_coding_mode!

      expect {
        get "/api/v1/app/chats/#{chat.id}/coding_diff"
      }.to have_enqueued_job(ChatCodingRelayRefreshJob).with(chat.id).on_queue("chat")

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "code")).to eq("relay_unavailable")
      expect(parse_body.dig("error", "retry_after")).to eq(30)
      expect(response.headers["Retry-After"]).to eq("30")
    end

    it "returns 503, clears stale credentials, and queues a refresh when the relay connection is refused" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42",
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
      enable_coding_mode!
      stub_request(:get, "http://127.0.0.1:9283/workspace/diff")
        .with(query: hash_including("session_id" => chat.id.to_s))
        .to_raise(Errno::ECONNREFUSED)

      get "/api/v1/app/chats/#{chat.id}/coding_diff"

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.dig("error", "code")).to eq("relay_unavailable")
      expect(chat.reload.coding_relay_address).to be_nil
      expect(chat.coding_relay_token).to be_nil
    end

    it "404s when the coding_mode feature flag is off" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, coding_checkout_branch: "syrus-chat-42")
      enable_coding_mode!(enabled: false)

      get "/api/v1/app/chats/#{chat.id}/coding_diff"

      expect(response).to have_http_status(:not_found)
    end

    it "includes new paths in the standard chat payload" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user)

      get "/api/v1/app/chats/#{chat.id}"

      expect(parse_body.fetch("paths")).not_to include(
        "app_coding_files_path",
        "app_coding_commits_path",
        "app_coding_file_path",
        "app_coding_diff_path"
      )
    end
  end

  it "answers an active agent question and enqueues a new chat turn" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    question = chat.agent_questions.create!(questions: [ { "question" => "Which branch?", "options" => [ "main", "release" ], "multiple" => false } ], asked_at: Time.current)

    post "/api/v1/app/chats/#{chat.id}/agent_questions/#{question.id}/answer", params: { answers: [ "release" ] }

    expect(response).to have_http_status(:ok)
    expect(question.reload.answers).to eq([ "release" ])
    expect(question.answered_at).to be_present
    expect(chat.messages.order(:created_at, :id).last).to have_attributes(
      role: "user",
      sender_user_id: user.id
    )
    expect(chat.messages.order(:created_at, :id).last.content["text"]).to include("A1: release")
    expect(parse_body["agent_questions"]).to eq([])
    expect(parse_body).not_to have_key("messages")
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, chat.messages.last.id)
  end

  it "lets the owner answer a delegated agent question in its response chat" do
    sign_in_as(user)
    owner_chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    response_chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    question = owner_chat.agent_questions.create!(
      questions: [ { "question" => "Which branch?", "options" => [ "main", "release" ], "multiple" => false } ],
      asked_at: Time.current,
      response_chat_session: response_chat
    )

    post "/api/v1/app/chats/#{owner_chat.id}/agent_questions/#{question.id}/answer", params: { answers: [ "release" ] }

    expect(response).to have_http_status(:ok)
    expect(question.reload.answers).to eq([ "release" ])
    answer = response_chat.messages.where(role: "user").sole
    expect(answer).to have_attributes(sender_user_id: user.id)
    expect(ChatTurnJob).to have_been_enqueued.with(response_chat.id, answer.id)
  end

  it "answers a batch of questions atomically, including a multi-select entry" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    question = chat.agent_questions.create!(questions: [
      { "question" => "Which branch?", "options" => [ "main", "release" ], "multiple" => false },
      { "question" => "Which environments?", "options" => [ "staging", "production" ], "multiple" => true }
    ], asked_at: Time.current)

    post "/api/v1/app/chats/#{chat.id}/agent_questions/#{question.id}/answer",
      params: { answers: [ "release", [ "staging", "production" ] ] }, as: :json

    expect(response).to have_http_status(:ok)
    expect(question.reload.answers).to eq([ "release", [ "staging", "production" ] ])
    expect(question.answered_at).to be_present
  end

  it "does not enqueue a ChatTurnJob when answering an agent question while a turn is already running" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    SpawnedProcess.create!(
      kind: "agent",
      command: "claude --print",
      workdir: chat.workspace_root.to_s,
      hostname: "worker-1",
      started_at: Time.current,
      pid: 1234
    )
    question = chat.agent_questions.create!(questions: [ { "question" => "Which branch?", "options" => [ "main", "release" ], "multiple" => false } ], asked_at: Time.current)

    post "/api/v1/app/chats/#{chat.id}/agent_questions/#{question.id}/answer", params: { answers: [ "release" ] }

    expect(response).to have_http_status(:ok)
    expect(question.reload.answers).to eq([ "release" ])
    expect(ChatTurnJob).not_to have_been_enqueued
  end

  it "rejects blank or inactive agent question answers" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    question = chat.agent_questions.create!(questions: [ { "question" => "Continue?", "options" => nil, "multiple" => false } ], asked_at: Time.current)

    post "/api/v1/app/chats/#{chat.id}/agent_questions/#{question.id}/answer", params: { answers: [ " " ] }

    expect(response).to have_http_status(:unprocessable_content)
    expect(question.reload.answers).to be_nil

    question.expire!
    post "/api/v1/app/chats/#{chat.id}/agent_questions/#{question.id}/answer", params: { answers: [ "yes" ] }

    expect(response).to have_http_status(:unprocessable_content)
    expect(question.reload.answers).to be_nil
  end

  it "rejects answers for malformed persisted agent questions without raising" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    question = chat.agent_questions.build(questions: nil, asked_at: Time.current)
    question.save!(validate: false)

    post "/api/v1/app/chats/#{chat.id}/agent_questions/#{question.id}/answer", params: { answers: [ "yes" ] }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.question_inactive"))
    expect(question.reload.answers).to be_nil
  end

  it "queues, edits, and deletes a message while a chat turn is active" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    chat.messages.create!(role: "user", content: { "text" => "Start mapping" })
    SpawnedProcess.create!(
      kind: "agent",
      command: "claude --print",
      workdir: chat.workspace_root.to_s,
      hostname: "worker-1",
      pid: 12345,
      started_at: Time.current
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/queued_messages", params: { chat_message: { text: "Inspect the aqueducts" } }
    }.to change(ChatQueuedMessage, :count).by(1)
    expect(ChatMessage.count).to eq(1)
    expect(ChatTurnJob).not_to have_been_enqueued

    expect(response).to have_http_status(:ok)
    queued_message = chat.chat_queued_messages.last
    expect(parse_body["message"]).to eq("Message queued.")
    expect(parse_body["queued_messages"]).to contain_exactly(include(
      "id" => queued_message.id,
      "text" => "Inspect the aqueducts",
      "app_update_path" => "/api/v1/app/chats/#{chat.id}/queued_messages/#{queued_message.id}",
      "app_delete_path" => "/api/v1/app/chats/#{chat.id}/queued_messages/#{queued_message.id}"
    ))

    patch "/api/v1/app/chats/#{chat.id}/queued_messages/#{queued_message.id}", params: { chat_message: { text: "Inspect the forum" } }

    expect(response).to have_http_status(:ok)
    expect(queued_message.reload.text).to eq("Inspect the forum")
    expect(parse_body["queued_messages"]).to contain_exactly(include("id" => queued_message.id, "text" => "Inspect the forum"))

    expect {
      delete "/api/v1/app/chats/#{chat.id}/queued_messages/#{queued_message.id}"
    }.to change { chat.reload.queued_messages.count }.from(1).to(0)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Queued message deleted.")
    expect(parse_body["queued_messages"]).to eq([])
  end

  it "preserves queued message attachments in controls payload and text edits" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    chat.messages.create!(role: "user", content: { "text" => "Start mapping" })
    SpawnedProcess.create!(
      kind: "agent",
      command: "claude --print",
      workdir: chat.workspace_root.to_s,
      hostname: "worker-1",
      pid: 12345,
      started_at: Time.current
    )
    stored = create_stored_attachment(chat, name: "shot.png", mime_type: "image/png", bytes: "image-bytes")
    attachment = { id: stored.id }
    persisted = { "id" => stored.id, "name" => "shot.png", "mime_type" => "image/png", "size" => 11 }
    rendered = persisted.merge("url" => "/api/v1/app/chats/#{chat.id}/attachments/#{stored.id}/file")

    post "/api/v1/app/chats/#{chat.id}/queued_messages", params: { chat_message: { text: "", attachments: [ attachment ] } }

    expect(response).to have_http_status(:ok)
    queued_message = chat.chat_queued_messages.last
    expect(queued_message.content).to include("text" => "", "attachments" => [ persisted ])
    expect(parse_body["queued_messages"]).to contain_exactly(include(
      "id" => queued_message.id,
      "text" => "",
      "attachments" => [ rendered ]
    ))

    patch "/api/v1/app/chats/#{chat.id}/queued_messages/#{queued_message.id}", params: { chat_message: { text: "Please inspect this" } }

    expect(response).to have_http_status(:ok)
    expect(queued_message.reload.content).to include("text" => "Please inspect this", "attachments" => [ persisted ])
    expect(parse_body["queued_messages"]).to contain_exactly(include(
      "id" => queued_message.id,
      "text" => "Please inspect this",
      "attachments" => [ rendered ]
    ))
  end

  it "creates, updates, reorders, and destroys scratchpad items" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)

    expect {
      post "/api/v1/app/chats/#{chat.id}/scratchpad_items", params: { scratchpad_item: { content: "First draft" } }
    }.to change(ChatScratchpadItem, :count).by(1)

    expect(response).to have_http_status(:ok)
    item = chat.scratchpad_items.last
    expect(parse_body["message"]).to eq("Scratch pad item added.")
    expect(parse_body).not_to have_key("messages")
    expect(parse_body.dig("chat", "entity_revision")).to eq(chat.reload.entity_revision)
    expect(parse_body["scratchpad_items"]).to contain_exactly(include(
      "id" => item.id,
      "content" => "First draft",
      "app_update_path" => "/api/v1/app/chats/#{chat.id}/scratchpad_items/#{item.id}",
      "app_delete_path" => "/api/v1/app/chats/#{chat.id}/scratchpad_items/#{item.id}"
    ))

    post "/api/v1/app/chats/#{chat.id}/scratchpad_items", params: { scratchpad_item: { content: "Second draft" } }
    item2 = chat.scratchpad_items.ordered.last

    expect(item.reload.position).to eq(0)
    expect(item2.position).to eq(1)

    patch "/api/v1/app/chats/#{chat.id}/scratchpad_items/#{item.id}", params: { scratchpad_item: { content: "Updated first draft" } }

    expect(response).to have_http_status(:ok)
    expect(item.reload.content).to eq("Updated first draft")
    expect(parse_body["scratchpad_items"]).to contain_exactly(
      include("id" => item.id, "content" => "Updated first draft"),
      include("id" => item2.id, "content" => "Second draft")
    )

    patch "/api/v1/app/chats/#{chat.id}/scratchpad_items/reorder", params: { ids: [ item2.id, item.id ] }

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Scratch pad items reordered.")
    expect(item2.reload.position).to eq(0)
    expect(item.reload.position).to eq(1)

    expect {
      delete "/api/v1/app/chats/#{chat.id}/scratchpad_items/#{item.id}"
    }.to change { chat.scratchpad_items.count }.from(2).to(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Scratch pad item deleted.")
    expect(parse_body["scratchpad_items"]).to contain_exactly(include("id" => item2.id))
  end

  it "creates attachment-only scratchpad items and preserves attachments on text-only edits" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    stored = create_stored_attachment(chat, name: "diagram.png", mime_type: "image/png", bytes: "image-bytes")
    attachment = { id: stored.id }
    persisted = { "id" => stored.id, "name" => "diagram.png", "mime_type" => "image/png", "size" => 11 }
    rendered = persisted.merge("url" => "/api/v1/app/chats/#{chat.id}/attachments/#{stored.id}/file")

    post "/api/v1/app/chats/#{chat.id}/scratchpad_items", params: { scratchpad_item: { content: "", attachments: [ attachment ] } }

    expect(response).to have_http_status(:ok)
    item = chat.scratchpad_items.last
    expect(item.draft_content.text).to eq("")
    expect(item.draft_content.attachments).to eq([ rendered ])
    expect(parse_body["scratchpad_items"]).to contain_exactly(include(
      "id" => item.id,
      "content" => "",
      "text" => "",
      "attachments" => [ rendered ]
    ))

    patch "/api/v1/app/chats/#{chat.id}/scratchpad_items/#{item.id}", params: { scratchpad_item: { content: "Inspect this image" } }

    expect(response).to have_http_status(:ok)
    expect(item.reload.draft_content.attachments).to eq([ rendered ])
    expect(parse_body["scratchpad_items"]).to contain_exactly(include(
      "id" => item.id,
      "content" => "Inspect this image",
      "attachments" => [ rendered ]
    ))
  end

  it "rejects blank content when creating a scratchpad item" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)

    post "/api/v1/app/chats/#{chat.id}/scratchpad_items", params: { scratchpad_item: { content: "   " } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.content_blank"))
  end

  it "rejects blank content when updating a scratchpad item" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    item = chat.scratchpad_items.create!(content: "Draft", position: 0)

    patch "/api/v1/app/chats/#{chat.id}/scratchpad_items/#{item.id}", params: { scratchpad_item: { content: "" } }

    expect(response).to have_http_status(:unprocessable_content)
  end

  it "rejects reorder with ids from another session" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    other_chat = ChatSession.create!(user: user, repository: repository)
    other_item = other_chat.scratchpad_items.create!(content: "Other", position: 0)

    patch "/api/v1/app/chats/#{chat.id}/scratchpad_items/reorder", params: { ids: [ other_item.id ] }

    expect(response).to have_http_status(:not_found)
  end

  it "includes scratchpad_items_count in the chat index payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    chat.scratchpad_items.create!(content: "Idea A", position: 0)
    chat.scratchpad_items.create!(content: "Idea B", position: 1)

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    chat_record = parse_body.dig("groups", 0, "chats")&.find { |c| c["id"] == chat.id }
    expect(chat_record).not_to be_nil
    expect(chat_record["scratchpad_items_count"]).to eq(2)
  end

  it "preserves media (video_walkthrough_id) when editing a queued walkthrough message's note" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user)
    queued = chat.chat_queued_messages.create!(content: { "text" => "", "video_walkthrough_id" => 7, "source" => "walkthrough" })

    patch "/api/v1/app/chats/#{chat.id}/queued_messages/#{queued.id}", params: { chat_message: { text: "focus on save" } }

    expect(response).to have_http_status(:ok)
    content = queued.reload.content
    expect(content["text"]).to eq("focus on save")
    expect(content["video_walkthrough_id"]).to eq(7)
    expect(content["source"]).to eq("walkthrough")
  end

  it "allows clearing a media-carrying queued message's note to blank" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user)
    queued = chat.chat_queued_messages.create!(content: { "text" => "note", "video_walkthrough_id" => 7 })

    patch "/api/v1/app/chats/#{chat.id}/queued_messages/#{queued.id}", params: { chat_message: { text: "" } }

    expect(response).to have_http_status(:ok)
    expect(queued.reload.content["video_walkthrough_id"]).to eq(7)
    expect(queued.content["text"]).to eq("")
  end

  it "stores valid file attachments on a queued chat message" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    chat.messages.create!(role: "user", content: { "text" => "Start mapping" })
    SpawnedProcess.create!(
      kind: "agent",
      command: "claude --print",
      workdir: chat.workspace_root.to_s,
      hostname: "worker-1",
      pid: 12345,
      started_at: Time.current
    )
    stored = create_stored_attachment(chat, name: "brief.pdf", mime_type: "application/pdf", bytes: "%PDF-1.7")
    attachment = { id: stored.id }

    expect {
      post "/api/v1/app/chats/#{chat.id}/queued_messages", params: {
        chat_message: {
          text: "Inspect the brief",
          attachments: [ attachment ]
        }
      }
    }.to change(ChatQueuedMessage, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(chat.reload.chat_queued_messages.last.content).to eq(
      "_sender_user_id" => user.id,
      "text" => "Inspect the brief",
      "attachments" => [
        {
          "id" => stored.id,
          "name" => "brief.pdf",
          "mime_type" => "application/pdf",
          "size" => 8
        }
      ]
    )
  end

  it "sends a queued-message request immediately when the chat is idle" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)

    expect {
      post "/api/v1/app/chats/#{chat.id}/queued_messages", params: { chat_message: { text: "Start now" } }
    }.to change(ChatQueuedMessage, :count).by(1)
      .and change(ChatMessage, :count).by(1)
      .and have_enqueued_job(ChatTurnJob)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Message sent.")
    expect(chat.reload.queued_messages).to be_empty
    expect(chat.chat_queued_messages.last.delivered_at).to be_present
    expect(chat.messages.last.content).to eq("text" => "Start now")
  end

  it "retries title generation from a queued message when the stored title is a failed-generation fallback" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: repository.name, title_auto_fallback: true, last_message_at: Time.current)
    first = chat.messages.create!(role: "user", content: { "text" => "Build the calendar" }, created_at: 1.hour.ago, skip_turn_trigger: true)

    post "/api/v1/app/chats/#{chat.id}/queued_messages", params: { chat_message: { text: "continue" } }

    expect(response).to have_http_status(:ok)
    expect(ChatTitleJob).to have_been_enqueued.with(chat.id, first.id)
  end

  it "does not return another user's private chat payload or messages" do
    sign_in_as(user)
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "other", name: "private")
    other_chat = ChatSession.create!(user: other_user, repository: other_repo, title: "Private chat")
    other_chat.messages.create!(role: "user", content: { "text" => "Private message" })
    other_chat.create_whiteboard!(
      scene_json: { "elements" => [ { "id" => "private-box" } ], "appState" => {}, "files" => {} },
      version: 1
    )

    get "/api/v1/app/chats/#{other_chat.id}"

    expect(response).to have_http_status(:not_found)
    expect(response.body).not_to include("Private chat")
    expect(response.body).not_to include("Private message")
    expect(response.body).not_to include("private-box")

    get "/api/v1/app/chats/#{other_chat.id}/messages"

    expect(response).to have_http_status(:not_found)
    expect(response.body).not_to include("Private message")
  end

  it "resolves bookmark anchors to rendered chat messages" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    chat.messages.create!(role: "assistant", content: { "text" => "Preparing an epic." })
    tool_message = chat.messages.create!(
      role: "tool_use",
      tool_name: "mcp__syrus-chat-sidecar__set_bookmark",
      content: { "name" => "mcp__syrus-chat-sidecar__set_bookmark", "input" => { "label" => "Wisdom App Epic", "kind" => "epic_origin" } }
    )
    proposal_message = chat.messages.create!(role: "assistant", content: { "text" => "Epic proposal proposed." })
    tool_message.bookmarks.create!(label: "Wisdom App Epic", kind: "epic_origin")

    get "/api/v1/app/chats/#{chat.id}/bookmarks"

    expect(response).to have_http_status(:ok)
    expect(parse_body["bookmarks"]).to contain_exactly(
      include(
        "label" => "Wisdom App Epic",
        "chat_message_id" => tool_message.id,
        "anchor_message_id" => proposal_message.id
      )
    )
  end

  it "resolves non-rendered bookmark anchors without per-bookmark sorted chat-message scans" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    chat.messages.create!(role: "assistant", content: { "text" => "First rendered message." })
    tool_a = chat.messages.create!(role: "tool_use", tool_name: "set_bookmark", content: { "name" => "set_bookmark" })
    second = chat.messages.create!(role: "assistant", content: { "text" => "Second rendered message." })
    tool_b = chat.messages.create!(role: "tool_use", tool_name: "set_bookmark", content: { "name" => "set_bookmark" })
    tool_a.bookmarks.create!(label: "First tool", kind: "topic")
    baseline = capture_sql { get "/api/v1/app/chats/#{chat.id}/bookmarks" }
    tool_b.bookmarks.create!(label: "Second tool", kind: "topic")

    queries = capture_sql { get "/api/v1/app/chats/#{chat.id}/bookmarks" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["bookmarks"]).to contain_exactly(
      include("label" => "First tool", "chat_message_id" => tool_a.id, "anchor_message_id" => second.id),
      include("label" => "Second tool", "chat_message_id" => tool_b.id, "anchor_message_id" => second.id)
    )
    expect_batched_reads(baseline, queries, %w[chat_messages chat_bookmarks])
  end

  it "loads only bookmarked messages in chronological order without per-bookmark queries" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    first = chat.messages.create!(role: "assistant", content: { "text" => "First" }, created_at: 2.minutes.ago)
    second = chat.messages.create!(role: "assistant", content: { "text" => "Second" }, created_at: 1.minute.ago)
    second.bookmarks.create!(label: "Second topic", kind: "topic")
    baseline = capture_sql { get "/api/v1/app/chats/#{chat.id}/bookmarks" }
    first.bookmarks.create!(label: "First topic", kind: "topic")

    queries = capture_sql { get "/api/v1/app/chats/#{chat.id}/bookmarks" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["bookmarks"].map { |bookmark| bookmark["label"] }).to eq([ "First topic", "Second topic" ])
    expect_batched_reads(baseline, queries, %w[chat_messages chat_bookmarks])
    expect(queries.grep(/SELECT .* FROM [`"]?chat_messages[`"]? WHERE .*chat_session_id/i)).to be_empty
  end

  it "serializes a heavy chat payload without repeated counts or duplicate participant/question loads" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    3.times do |index|
      chat.messages.create!(role: index.even? ? "user" : "assistant", content: { "text" => "Message #{index}" })
    end
    tool_message = chat.messages.create!(role: "tool_use", tool_use_id: "tool-1", tool_name: "mcp__syrus-chat-sidecar__pause_landing_queue", content: { "name" => "pause_landing_queue" })
    chat.chat_participants.create!(user: Factories.user, role: "member")
    chat.proposals.create!(slug: "optimize-chat", title: "Optimize chat", body: "Trim payload SQL.", repository: repository)
    chat.pending_actions.create!(action: "pause_landing_queue", state: "pending", tool_use_id: "tool-1")
    chat.chat_goals.create!(prompt: "Keep improving chat performance.", completion_condition: "Payload is fast.", mode_snapshot: { "mode" => "planning" })
    chat.scratchpad_items.create!(content: "Follow-up note", position: 0)
    chat.queued_messages.create!(content: { "text" => "Queued follow-up" })
    chat.agent_questions.create!(questions: [ { "question" => "Earlier?" } ], asked_at: 1.hour.ago, answered_at: Time.current)
    chat.agent_questions.create!(questions: [ { "question" => "Ship it?", "options" => [ "Yes", "No" ] } ], asked_at: Time.current)
    chat.create_whiteboard!(scene_json: { "elements" => [], "appState" => {}, "files" => {} }, version: 1)
    PreviewPanel.create!(chat_session: chat, title: "Payload preview").create_version!("index.html" => "<h1>Preview</h1>")

    baseline = capture_sql { get "/api/v1/app/chats/#{chat.id}" }
    expect(response).to have_http_status(:ok)
    3.times do |index|
      chat.messages.create!(role: "user", content: { "text" => "More #{index}" })
      chat.chat_participants.create!(user: Factories.user, role: "member")
      chat.agent_questions.create!(questions: [ { "question" => "Historical #{index}?" } ], asked_at: (index + 2).hours.ago, answered_at: Time.current)
      chat.proposals.create!(slug: "proposal-#{index}", title: "Proposal #{index}", body: "More work", repository: repository)
      tool = chat.messages.create!(role: "tool_use", tool_use_id: "extra-#{index}", tool_name: tool_message.tool_name, content: tool_message.content)
      chat.pending_actions.create!(action: "pause_landing_queue", state: "pending", tool_use_id: tool.tool_use_id, chat_message_id: tool.id)
      chat.chat_goals.create!(prompt: "Earlier goal #{index}", status: "completed")
      chat.scratchpad_items.create!(content: "Note #{index}", position: index + 1)
    end
    queries = capture_sql { get "/api/v1/app/chats/#{chat.id}" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["messages"].pluck("id")).to match_array(chat.messages.ids)
    expect(body.dig("chat", "participants").pluck("id")).to match_array(chat.chat_participants.pluck(:user_id))
    anchored = body["messages"].find { |message| message["id"] == tool_message.id }
    expect(anchored["pending_action"]).to include("action" => "pause_landing_queue")
    expect(body["scratchpad_items"].pluck("content")).to match_array(chat.scratchpad_items.pluck(:content))
    expect(body["queued_messages"]).to contain_exactly(include("text" => "Queued follow-up"))
    expect(body["agent_questions"]).to contain_exactly(include("questions" => [ include("question" => "Ship it?") ]))
    expect(body).not_to have_key("whiteboard")
    expect(body["preview_panels"]).to contain_exactly(include("title" => "Payload preview"))

    expect(body.fetch("chat")).to include(
      "pending_proposal_count" => chat.proposals.count + chat.pending_actions.count,
      "active_goal" => include("id" => chat.active_goal.id)
    )

    # The heavy chat currently needs five association reads and one summary query.
    # Allow one extra read, but never load the same participants or questions twice.
    fixed_reads = queries.grep(/FROM ["`]?chat_(?:goals|scratchpad_items|agent_questions|participants)\b/i)
    expect(fixed_reads.size).to be <= 7
    member_reads = fixed_reads.grep(/FROM ["`]?chat_(?:agent_questions|participants)\b/i)
    expect(member_reads).to eq(member_reads.uniq)
    expect_batched_reads(baseline, queries, %w[
      chat_proposals chat_pending_actions chat_goals chat_scratchpad_items chat_agent_questions chat_participants
    ])
  end

  it "loads bookmarks on demand through the bookmarks endpoint" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    message = chat.messages.create!(role: "assistant", content: { "text" => "Discuss **aqueducts**." })
    message.bookmarks.create!(label: "Aqueducts", kind: "topic")

    get "/api/v1/app/chats/#{chat.id}/bookmarks"

    expect(response).to have_http_status(:ok)
    expect(parse_body["bookmarks"]).to contain_exactly(include("label" => "Aqueducts", "chat_message_id" => message.id, "anchor_message_id" => message.id))
  end

  it "excludes bookmarks on soft-deleted messages from the bookmarks endpoint" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    message = chat.messages.create!(role: "assistant", content: { "text" => "Discuss **aqueducts**." })
    message.bookmarks.create!(label: "Aqueducts", kind: "topic")
    message.soft_delete_by!(user)

    get "/api/v1/app/chats/#{chat.id}/bookmarks"

    expect(response).to have_http_status(:ok)
    expect(parse_body["bookmarks"]).to eq([])
  end

  it "loads pins on demand through the pins endpoint" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    message = chat.messages.create!(role: "assistant", content: { "text" => "Discuss **aqueducts**." })
    message.pins.create!

    get "/api/v1/app/chats/#{chat.id}/pins"

    expect(response).to have_http_status(:ok)
    expect(parse_body["pins"]).to contain_exactly(include("chat_message_id" => message.id))
  end

  it "excludes pins on soft-deleted messages from the pins endpoint" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    message = chat.messages.create!(role: "assistant", content: { "text" => "Discuss **aqueducts**." })
    message.pins.create!
    message.soft_delete_by!(user)

    get "/api/v1/app/chats/#{chat.id}/pins"

    expect(response).to have_http_status(:ok)
    expect(parse_body["pins"]).to eq([])
  end

  it "does not embed chat navigation in the chat detail payload" do
    sign_in_as(user)
    current_chat = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Old but active",
      created_at: 3.days.ago,
      updated_at: 3.days.ago,
      last_message_at: Time.current
    )
    ChatSession.create!(
      user: user,
      repository: repository,
      title: "Middle",
      created_at: 2.days.ago,
      updated_at: 2.days.ago,
      last_message_at: 12.hours.ago,
      last_read_at: Time.current
    )
    ChatSession.create!(
      user: user,
      repository: repository,
      title: "Newest",
      created_at: 1.day.ago,
      updated_at: 1.day.ago,
      last_message_at: nil
    )

    get "/api/v1/app/chats/#{current_chat.id}"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["recent_chats"]).to eq([])
  end

  it "orders recent chats by last_message_at, ignoring updated_at bumps" do
    sign_in_as(user)
    recent_chat = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Recent",
      created_at: 2.days.ago,
      updated_at: 2.days.ago,
      last_message_at: 1.hour.ago
    )
    older_chat = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Older",
      created_at: 3.days.ago,
      updated_at: 3.days.ago,
      last_message_at: 1.day.ago
    )

    older_chat.touch

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |chat| chat.fetch("id") }).to start_with(recent_chat.id, older_chat.id)
  end

  it "does not reorder chats when a non-message operation bumps updated_at" do
    sign_in_as(user)
    messaged_chat = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Recent messages",
      created_at: 2.days.ago,
      updated_at: 2.days.ago,
      last_message_at: 1.hour.ago
    )
    renamed_chat = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Old chat",
      created_at: 3.days.ago,
      updated_at: 3.days.ago,
      last_message_at: 1.day.ago
    )

    renamed_chat.update_columns(updated_at: Time.current)

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    expect(group["chats"].map { |chat| chat.fetch("id") }).to start_with(messaged_chat.id, renamed_chat.id)
  end

  it "uses created_at as the sort key for chats without messages" do
    sign_in_as(user)
    messaged_chat = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Has messages",
      last_message_at: 2.hours.ago
    )
    recent_messageless = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Recent, no messages",
      last_message_at: nil
    )
    recent_messageless.update_columns(created_at: 1.hour.ago)
    old_messageless = ChatSession.create!(
      user: user,
      repository: repository,
      title: "Old, no messages",
      last_message_at: nil
    )
    old_messageless.update_columns(created_at: 4.hours.ago)

    get "/api/v1/app/chats"

    expect(response).to have_http_status(:ok)
    group = parse_body["groups"].find { |candidate| candidate["repository_id"] == repository.id }
    chat_ids = group["chats"].map { |chat| chat.fetch("id") }
    expect(chat_ids).to eq([ recent_messageless.id, messaged_chat.id, old_messageless.id ])
  end

  it "reports a running chat agent process in the app payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    SpawnedProcess.create!(
      kind: "agent",
      command: "claude --print",
      workdir: chat.workspace_root.to_s,
      hostname: "worker-1",
      started_at: Time.current,
      pid: 1234
    )

    baseline = capture_sql { get "/api/v1/app/chats/#{chat.id}" }
    3.times { |index| chat.messages.create!(role: "user", content: { "text" => "More #{index}" }) }
    queries = capture_sql { get "/api/v1/app/chats/#{chat.id}" }

    expect(response).to have_http_status(:ok)
    expect(parse_body).not_to have_key("agent_busy")
    expect(parse_body.dig("chat", "agent_busy")).to eq(true)
    expect_batched_reads(baseline, queries, %w[spawned_processes])
  end

  it "returns older messages as typed JSON for frontend rendering" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    messages = 40.times.map { |i| chat.messages.create!(role: "user", content: { "text" => "msg-#{i}" }) }

    get "/api/v1/app/chats/#{chat.id}/messages", params: { before: messages[30].id }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["has_more_older"]).to eq(false)
    expect(body["messages"].map { |message| message.fetch("id") }).to eq(messages.first(30).map(&:id))
    expect(body["messages"].first).to include(
      "type" => "message",
      "role" => "user",
      "content" => {},
      "text" => "msg-0"
    )
    expect(body["messages"].first).not_to have_key("html")
  end

  it "honors a bounded message page limit" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    messages = 5.times.map { |i| chat.messages.create!(role: "user", content: { "text" => "msg-#{i}" }) }

    get "/api/v1/app/chats/#{chat.id}/messages", params: { before: messages.last.id + 1, limit: 2 }

    expect(response).to have_http_status(:ok)
    expect(parse_body["has_more_older"]).to eq(true)
    expect(parse_body["messages"].map { |message| message.fetch("id") }).to eq(messages.last(2).map(&:id))
  end

  it "bounds and briefly caches mentionable queries" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    participant = Factories.user(first_name: "x" * 50, last_name: "y" * 49)
    prefix = participant.display_name
    chat.chat_participants.create!(user: participant, role: "member")
    path = "/api/v1/app/chats/#{chat.id}/mentionables"

    get path, params: { q: prefix + "y" * 400 }
    expect(parse_body.fetch("mentionables")).to include(include("id" => participant.id))
    get path, params: { q: prefix.first(99) + "z" }
    expect(parse_body.fetch("mentionables")).not_to include(include("id" => participant.id))
    participant.update!(first_name: "Changed")

    get path, params: { q: prefix }
    expect(parse_body.fetch("mentionables")).to include(include("id" => participant.id))

    travel 1.minute do
      get path, params: { q: prefix }
      expect(parse_body.fetch("mentionables")).not_to include(include("id" => participant.id))
    end
  end

  it "clamps message page limits to the supported range" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    (ChatMessageWindow::ROW_TARGET + 15).times { |i| chat.messages.create!(role: "user", content: { "text" => "msg-#{i}" }) }

    get "/api/v1/app/chats/#{chat.id}/messages", params: { limit: 0 }
    expect(parse_body["messages"].size).to eq(1)

    # A plain message is one row, so the row target decides this window and a
    # larger requested count cannot widen it.
    get "/api/v1/app/chats/#{chat.id}/messages", params: { limit: 1000 }
    expect(parse_body["messages"].size).to eq(ChatMessageWindow::ROW_TARGET)
    expect(parse_body["has_more_older"]).to be(true)
  end

  it "serves full message and shell content lazily" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    command = chat.chat_shell_commands.create!(user: user, command: "echo hi", output: "full output",
      outcome: "succeeded", exit_status: 0, started_at: 1.minute.ago, finished_at: Time.current)
    message = chat.messages.create!(role: "tool_result", content: {
      "text" => "derived text", "attachments" => [ { "id" => 1 } ],
      "content" => "full tool result", "chat_shell_command_id" => command.id
    })

    get "/api/v1/app/chats/#{chat.id}/messages/#{message.id}/content"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to eq(
      "v" => 1,
      "content" => message.content.except("text", "attachments"),
      "chat_shell_command_output" => "full output"
    )
  end

  it "forces the active-tail index for MySQL chat message pagination" do
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    sign_in_as(user)
    message = chat.messages.create!(role: "user", content: { "text" => "Page me" })
    connection = ActiveRecord::Base.connection
    if connection.adapter_name == "SQLite"
      # SQLite needs the MySQL hint removed at the driver boundary,
      # after Rails has emitted the SQL for the request.
      allow(connection).to receive(:adapter_name).and_return("Mysql2")
      allow(connection.raw_connection).to receive(:prepare).and_wrap_original do |original, sql, *args, &block|
        original.call(sql.gsub(" FORCE INDEX (idx_chat_messages_active_tail)", ""), *args, &block)
      end
    end

    queries = capture_sql do
      get "/api/v1/app/chats/#{chat.id}/messages", params: { before: message.id + 1, limit: 31 }
    end
    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("messages").pluck("id")).to eq([ message.id ])
    pages = queries.grep(/FROM ["`]?chat_messages["`]?.*id\s*<.*ORDER BY/im)
    expect(pages).not_to be_empty
    expect(pages).to all(include("FORCE INDEX (idx_chat_messages_active_tail)"))
    expect(pages).to all(match(/["`]?chat_messages["`]?\.[ "`]?deleted_at["`]? IS NULL/i))
  end

  it "keeps proposal bodies as text instead of pre-rendered HTML" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = ChatProposal.create!(
      chat_session: chat,
      slug: "auth-map",
      title: "Map auth flow",
      body: "Trace **auth** and `<script>`."
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    get "/api/v1/app/chats/#{chat.id}"

    proposal_payload = parse_body["messages"].first.fetch("proposal")
    expect(proposal_payload).to include("body" => "Trace **auth** and `<script>`.")
    expect(proposal_payload).not_to have_key("body_html")

    get "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}"
    expect(parse_body).to eq("v" => 1, "proposal" => { "id" => proposal.id, "body" => "Trace **auth** and `<script>`." })
  end

  it "serializes direct proposal route metadata in chat payloads" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = ChatProposal.create!(
      chat_session: chat,
      slug: "hold-auth",
      title: "Hold auth",
      body: "Keep this for later.",
      kind: "job",
      route_to_backlog: true
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    get "/api/v1/app/chats/#{chat.id}"

    proposal_payload = parse_body["messages"].first.fetch("proposal")
    expect(proposal_payload).to include(
      "route_to_backlog" => true
    )
    expect(proposal_payload).not_to have_key("route_label")
  end

  it "includes media refs for child proposal payloads" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    snapshot = Whiteboard::Snapshot.create!(
      chat_session: chat,
      name: "Annotated proposal",
      scene_json: { "elements" => [], "appState" => {} },
      snapshot_kind: "manual",
      element_count: 0
    )
    parent = ChatProposal.create!(
      chat_session: chat,
      kind: "epic",
      slug: "media-epic",
      title: "Media Epic",
      body: "Parent."
    )
    child = ChatProposal.create!(
      chat_session: chat,
      parent_proposal: parent,
      slug: "media-child",
      title: "Media Child",
      body: "Child.",
      media_ids: [ "snapshot:#{snapshot.id}" ]
    )
    chat.messages.create!(role: "assistant", proposal: parent, content: { "text" => "Proposal proposed." })

    get "/api/v1/app/chats/#{chat.id}"

    child_payload = parse_body["messages"].first.fetch("proposal").fetch("children").find { |item| item["id"] == child.id }
    expect(child_payload["media_ids"]).to eq([ "snapshot:#{snapshot.id}" ])
  end

  it "updates a proposed proposal title, body, dependencies, and media refs" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    snapshot = Whiteboard::Snapshot.create!(
      chat_session: chat,
      name: "Edited media",
      scene_json: { "elements" => [], "appState" => {} },
      snapshot_kind: "manual",
      element_count: 0
    )
    proposal = ChatProposal.create!(chat_session: chat, slug: "build-ui", title: "Build UI", body: "Old body.")
    old_dependency = ChatProposal.create!(chat_session: chat, slug: "old-api", title: "Old API", body: "Old dependency.")
    new_dependency = ChatProposal.create!(chat_session: chat, slug: "new-api", title: "New API", body: "New dependency.")
    ChatProposalDependency.create!(proposal: proposal, depends_on: old_dependency)
    job_dependency = Factories.job_record(repository: repository, issue_title: "Existing Job")
    epic_dependency = Factories.epic(user: user, repository: repository, title: "Existing Epic")
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      proposal: {
        title: "Build better UI",
        body: "New body.",
        dependency_slugs: [ new_dependency.slug ],
        depends_on_job_ids: [ job_dependency.id ],
        depends_on_epic_ids: [ epic_dependency.id ],
        media_ids: [ "snapshot:#{snapshot.id}" ]
      }
    }

    expect(response).to have_http_status(:ok)
    proposal.reload
    expect(proposal.title).to eq("Build better UI")
    expect(proposal.body).to eq("New body.")
    expect(proposal.dependencies).to contain_exactly(new_dependency)
    expect(proposal.depends_on_job_ids).to eq([ job_dependency.id ])
    expect(proposal.depends_on_epic_ids).to eq([ epic_dependency.id ])
    expect(proposal.media_ids).to eq([ "snapshot:#{snapshot.id}" ])
    expect(proposal.edited_at).to be_present
    expect(parse_body.dig("proposal", "title")).to eq("Build better UI")
    expect(parse_body.dig("proposal", "depends_on_job_ids")).to eq([ job_dependency.id ])
    expect(parse_body.dig("proposal", "media_ids")).to eq([ "snapshot:#{snapshot.id}" ])
    expect(parse_body.dig("message")).to eq("Proposal updated.")
  end

  it "edits a production gate before either cross-repository Job exists and resolves it on confirmation" do
    sign_in_as(user)
    consumer = Factories.repository(user: user, owner: "acme", name: "consumer")
    chat = ChatSession.create!(user: user, repository: consumer)
    upstream = chat.proposals.create!(repository: repository, slug: "release", title: "Release", body: "Publish.")
    downstream = chat.proposals.create!(repository: consumer, slug: "consume", title: "Consume", body: "Use it.")
    stage = SyrusYml::DeploymentStage.new(name: "production", label: "Production", tag: "production", tag_pattern: nil)
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
    )
    path = "/api/v1/app/chats/#{chat.id}/proposals"
    gate = { proposal_slug: upstream.slug, satisfaction_mode: "deployment_stage", required_deployment_stage_name: "production" }
    patch "#{path}/#{downstream.id}", params: { proposal: { dependency_requirements: [ gate ] } }, as: :json
    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("proposal", "dependency_requirements")).to eq([ gate.stringify_keys ])
    expect([ upstream.reload.job, downstream.reload.job ]).to eq([ nil, nil ])

    patch "#{path}/#{downstream.id}", params: {
      proposal: { dependency_requirements: [ gate.merge(required_deployment_stage_name: "missing") ] }
    }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).to include("release", "missing", repository.slug)
    post "#{path}/#{downstream.id}/confirm"
    expect(response).to have_http_status(:ok)
    edge = downstream.reload.job.dependencies.sole
    expect(edge.unresolved_chat_proposal).to eq(upstream)
    post "#{path}/#{upstream.id}/confirm"
    expect(response).to have_http_status(:ok)
    expect(edge.reload).to have_attributes(depends_on_job: upstream.reload.job, satisfaction_mode: "deployment_stage",
      required_deployment_stage_name: "production")
  end

  it "edits mixed whole-Epic gates independently of Epic prerequisites and drops removed gates" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    job = Factories.job_record(user: user, repository: repository)
    chat.proposals.create!(slug: "publish", title: "Publish", body: "Publish.")
    chat.proposals.create!(slug: "prepare", kind: "epic", title: "Prepare", body: "Prepare.")
    epic = chat.proposals.create!(slug: "consume", kind: "epic", title: "Consume", body: "Consume.")
    path = "/api/v1/app/chats/#{chat.id}/proposals/#{epic.id}"
    landed = { job_id: job.id, satisfaction_mode: "landed" }
    patch path, params: { proposal: { dependency_slugs: %w[prepare publish], depends_on_job_ids: [], dependency_requirements: [ landed ] } }, as: :json
    expect(response).to have_http_status(:ok)
    expect(epic.reload.epic_dependency_tokens).to eq([ "prepare" ])
    expect(epic.dependency_requirements).to include("proposal_slug" => "publish", "satisfaction_mode" => "success")
    closed = { proposal_slug: "publish", satisfaction_mode: "closed" }
    patch path, params: { proposal: { dependency_requirements: [ closed ] } }, as: :json
    expect(parse_body.dig("proposal", "dependency_requirements")).to contain_exactly(landed.stringify_keys, closed.stringify_keys)
    patch path, params: { proposal: { dependency_slugs: [ "prepare" ], dependency_requirements: [ closed ] } }, as: :json
    expect(epic.reload.dependency_requirements).to eq([ landed.stringify_keys ])
    expect(epic.dependencies.pluck(:slug)).to eq([ "prepare" ])
  end

  it "rejects a legacy Epic slug that would read a filed Epic using the chat owner's access" do
    private_epic = Factories.epic(user: user, repository: repository)
    member = Factories.user(admin: false)
    chat = ChatSession.create!(user: user, repository: repository)
    chat.chat_participants.create!(user: member, role: "member")
    expect(Epic.accessible_to(user)).to include(private_epic)
    expect(Epic.accessible_to(member)).not_to include(private_epic)
    upstream = chat.proposals.create!(kind: "epic", slug: "legacy", title: "Prepare", body: "Prepare.")
    token = "epic:#{private_epic.id}"
    upstream.update_column(:slug, token) # Existing proposals can predate the reserved slug validation.
    downstream = chat.proposals.create!(kind: "epic", slug: "ship", title: "Ship", body: "Ship.")
    sign_in_as(member)

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{downstream.id}", params: {
      proposal: { dependency_slugs: [ token ], depends_on_epic_ids: [] }
    }, as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to include(token, "reserved")
    expect(downstream.reload.epic_dependency_tokens).to be_empty
    expect(downstream.dependencies).to be_empty
  end

  it "retains both prerequisites when a Job slug matches a resolved Epic token during another edit" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    token = "epic:#{Factories.epic(user: user, repository: repository).id}"
    upstream = chat.proposals.create!(slug: token, title: "Publish", body: "Publish.")
    gate = { "proposal_slug" => token, "satisfaction_mode" => "landed" }
    epic = chat.proposals.create!(slug: "ship", kind: "epic", title: "Ship", body: "Ship.",
      epic_depends_on_tokens: JSON.generate([ token ]), dependency_requirements: [ gate ])
    epic.dependency_edges.create!(depends_on: upstream)
    job = Factories.job_record(user: user, repository: repository)

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{epic.id}", params: { proposal: {
      dependency_requirements: [ { job_id: job.id, satisfaction_mode: "closed" } ]
    } }, as: :json

    expect(response).to have_http_status(:ok)
    expect(epic.reload.epic_dependency_tokens).to eq([ token ])
    expect(epic.dependencies).to contain_exactly(upstream)
    expect(epic.dependency_requirements).to contain_exactly(gate, { "job_id" => job.id, "satisfaction_mode" => "closed" })
  end

  [ true, false ].each do |keep_epic|
    it "files only the selected prerequisite when a Job slug matches an Epic token (keep Epic: #{keep_epic})" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      platform = Factories.epic(user: user, repository: repository)
      token = "epic:#{platform.id}"
      upstream = chat.proposals.create!(slug: token, title: "Publish", body: "Publish.")
      gate = { "proposal_slug" => token, "satisfaction_mode" => "landed" }
      epic = chat.proposals.create!(slug: "ship", kind: "epic", title: "Ship", body: "Ship.",
        epic_depends_on_tokens: JSON.generate([ token ]), dependency_requirements: [ gate ])
      epic.dependency_edges.create!(depends_on: upstream)
      chat.proposals.create!(parent_proposal: epic, slug: "client", kind: "job", title: "Client", body: "Build.")
      path = "/api/v1/app/chats/#{chat.id}/proposals/#{epic.id}"

      patch path, params: { proposal: { title: "Ship client" } }, as: :json
      card = parse_body.fetch("proposal")
      expect(card.fetch("dependency_slugs")).to eq([ token ])
      expect(card.fetch("depends_on_epic_ids")).to eq([ platform.id ])
      expect(card.fetch("dependencies")).to contain_exactly(
        include("slug" => token, "title" => "Publish"), include("epic_id" => platform.id)
      )

      patch path, params: { proposal: {
        dependency_slugs: keep_epic ? [] : [ token ], depends_on_epic_ids: keep_epic ? [ platform.id ] : [],
        dependency_requirements: [ gate ]
      } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(epic.reload.dependency_requirements).to eq(keep_epic ? [] : [ gate ])
      expect(epic.epic_dependency_tokens).to eq(keep_epic ? [ token ] : [])
      post "#{path}/confirm"
      expect(response).to have_http_status(:ok), response.body
      edge = epic.reload.epic.dependencies.sole
      if keep_epic
        expect(edge.depends_on_epic).to eq(platform)
      else
        expect(edge).to have_attributes(unresolved_chat_proposal: upstream, satisfaction_mode: "landed")
      end
    end
  end

  it "removes an implicit sibling edge even when the form sends its stale success requirement" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    epic = chat.proposals.create!(slug: "ship", kind: "epic", title: "Ship", body: "Ship.")
    sibling = chat.proposals.create!(parent_proposal: epic, slug: "api", kind: "job", title: "API", body: "Publish.")
    child = chat.proposals.create!(parent_proposal: epic, slug: "ui", kind: "job", title: "UI", body: "Build.")
    child.dependency_edges.create!(depends_on: sibling)

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{child.id}", params: { proposal: {
      dependency_slugs: [], dependency_requirements: [ { proposal_slug: sibling.slug, satisfaction_mode: "success" } ]
    } }, as: :json

    expect(response).to have_http_status(:ok)
    expect(child.reload.dependencies).to be_empty
    expect(child.dependency_requirements).to eq([])
    expect(parse_body.dig("proposal", "dependency_requirements")).to eq([])
  end

  it "reuses linked Epic prerequisites when refreshing a parent after a child edit" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    slugs = %w[storage api client]
    parent = chat.proposals.create!(kind: "epic", slug: "ship", title: "Ship", body: "Ship.",
      epic_depends_on_tokens: JSON.generate(slugs))
    child = chat.proposals.create!(parent_proposal: parent, kind: "job", slug: "build", title: "Build", body: "Build.")
    anchors = slugs.map do |slug|
      upstream = chat.proposals.create!(kind: "epic", slug: slug, title: slug, body: "Prepare.")
      parent.dependency_edges.create!(depends_on: upstream)
      chat.messages.create!(role: "assistant", proposal: upstream, content: { "text" => slug }).id
    end

    queries = capture_sql do
      patch "/api/v1/app/chats/#{chat.id}/proposals/#{child.id}", params: { proposal: { title: "Build client" } }, as: :json
    end

    expect(response).to have_http_status(:ok)
    dependencies = parse_body.dig("parent_proposal", "dependencies")
    expect(dependencies.pluck("slug", "anchor_message_id")).to eq(slugs.zip(anchors))
    expect(queries.grep(/FROM ["`]?chat_proposals["`]?.*WHERE .*["`]?slug["`]? (?:=|IN)/i)).to be_empty
  end

  it "returns the refreshed Epic after a child edit and rejects a same-train landing gate" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    epic = chat.proposals.create!(slug: "ship", kind: "epic", title: "Ship", body: "Ship.")
    sibling = chat.proposals.create!(parent_proposal: epic, slug: "api", kind: "job", title: "API", body: "Publish.")
    child = chat.proposals.create!(parent_proposal: epic, slug: "ui", kind: "job", title: "UI", body: "Build.")
    other = chat.proposals.create!(slug: "external", title: "External", body: "Prepare.")
    path = "/api/v1/app/chats/#{chat.id}/proposals/#{child.id}"
    patch path, params: { proposal: {
      dependency_slugs: [ sibling.slug, other.slug ],
      dependency_requirements: [ { proposal_slug: other.slug, satisfaction_mode: "landed" } ]
    } }, as: :json
    expect(response).to have_http_status(:ok)
    updated = parse_body.dig("parent_proposal", "children").find { |entry| entry["id"] == child.id }
    expect(updated["dependency_requirements"]).to contain_exactly(
      { "proposal_slug" => sibling.slug, "satisfaction_mode" => "success" },
      { "proposal_slug" => other.slug, "satisfaction_mode" => "landed" }
    )
    patch path, params: { proposal: { dependency_requirements: [ { proposal_slug: sibling.slug, satisfaction_mode: "landed" } ] } }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).to include(sibling.slug, "merge train")
    expect(child.reload.dependency_requirements).to eq(updated["dependency_requirements"])
  end

  it "edits an unfiled slug gate without changing runtime dependencies" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)
    upstream = chat.proposals.create!(slug: "release", title: "Release", body: "Ship.")
    proposal = chat.proposals.create!(slug: "consume", title: "Consume", body: "Use it.")
    path = "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}"
    gate = { proposal_slug: upstream.slug, satisfaction_mode: "landed" }

    expect {
      patch path, params: { proposal: { title: "Use", body: "After landing.", dependency_requirements: [ gate ] } }, as: :json
      expect(response).to have_http_status(:ok)
      patch path, params: { proposal: { title: "Use API", body: "After landing." } }, as: :json
      expect(response).to have_http_status(:ok)
    }.not_to change(JobDependency, :count)
    expect(proposal.reload.dependencies.sole).to eq(upstream)
    expect(proposal.dependency_requirements).to eq([ gate.stringify_keys ])
    expect(proposal.job_id).to be_nil
  end

  it "preserves dependency requirements when editing a proposal without resubmitting them" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    # Transaction rollbacks can reuse a repository ID while the process cache is still warm.
    RepoDeploymentStagesReader.clear_cache!(repository)
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      deployment_stages:
        - name: staging
          label: Staging
          tag: staging
    YAML
    job_dependency = Factories.job_record(user: user, repository: repository, issue_title: "Existing Job")
    proposal = ChatProposal.create!(
      chat_session: chat,
      slug: "build-ui",
      title: "Build UI",
      body: "Old body.",
      depends_on_job_ids: [ job_dependency.id ],
      dependency_requirements: [
        {
          "job_id" => job_dependency.id,
          "satisfaction_mode" => "deployment_stage",
          "required_deployment_stage_name" => "staging"
        }
      ]
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      proposal: {
        title: "Build better UI",
        body: "New body.",
        dependency_slugs: [],
        depends_on_job_ids: [ job_dependency.id ],
        depends_on_epic_ids: []
      }
    }

    expect(response).to have_http_status(:ok)
    expect(proposal.reload.dependency_requirements).to contain_exactly(
      include(
        "job_id" => job_dependency.id,
        "satisfaction_mode" => "deployment_stage",
        "required_deployment_stage_name" => "staging"
      )
    )
    expect(parse_body.dig("proposal", "dependency_requirements")).to contain_exactly(
      include(
        "job_id" => job_dependency.id,
        "satisfaction_mode" => "deployment_stage",
        "required_deployment_stage_name" => "staging"
      )
    )
  ensure
    RepoDeploymentStagesReader.clear_cache!(repository)
  end

  it "updates backlog routing on a proposed direct Job proposal" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = ChatProposal.create!(chat_session: chat, slug: "build-ui", title: "Build UI", body: "Old body.", kind: "job")
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      proposal: {
        title: "Build UI",
        body: "Old body.",
        dependency_slugs: [],
        route_to_backlog: true
      }
    }

    expect(response).to have_http_status(:ok)
    expect(proposal.reload.route_to_backlog).to be(true)
    expect(parse_body.dig("proposal", "route_to_backlog")).to be(true)
    expect(parse_body.fetch("proposal")).not_to have_key("route_label")
  end

  it "rejects backlog routing updates on Epic child proposals" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    parent = ChatProposal.create!(chat_session: chat, slug: "ship-auth", title: "Ship auth", body: "Group it.", kind: "epic")
    child = parent.child_proposals.create!(chat_session: chat, slug: "auth-ui", title: "Auth UI", body: "Build it.", kind: "job")

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{child.id}", params: {
      proposal: {
        title: "Auth UI",
        body: "Build it.",
        dependency_slugs: [],
        route_to_backlog: true
      }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
    expect(child.reload.route_to_backlog).to be(false)
  end

  it "rejects proposal media refs from another chat on update" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    other_chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    other_snapshot = Whiteboard::Snapshot.create!(
      chat_session: other_chat,
      name: "Other chat media",
      scene_json: { "elements" => [], "appState" => {} },
      snapshot_kind: "manual",
      element_count: 0
    )
    proposal = ChatProposal.create!(chat_session: chat, slug: "build-ui", title: "Build UI", body: "Old body.")
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      proposal: {
        title: "Build better UI",
        body: "New body.",
        dependency_slugs: [],
        depends_on_job_ids: [],
        depends_on_epic_ids: [],
        media_ids: [ "snapshot:#{other_snapshot.id}" ]
      }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
    expect(proposal.reload).to have_attributes(title: "Build UI", body: "Old body.", media_ids: [])
  end

  it "removes the target epic from a proposed job proposal" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    epic = Factories.epic(user: user, repository: repository, title: "Existing Epic")
    proposal = chat.proposals.create!(
      slug: "auth-map",
      title: "Map auth",
      body: "Map it.",
      repository: repository,
      kind: "job",
      target_epic: epic
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      proposal: {
        title: "Map auth",
        body: "Map it.",
        dependency_slugs: [],
        target_epic_id: ""
      }
    }

    expect(response).to have_http_status(:ok)
    expect(proposal.reload.target_epic_id).to be_nil
    expect(parse_body.dig("proposal", "target_epic_id")).to be_nil
    expect(parse_body.dig("proposal", "target_epic_label")).to be_nil
  end

  it "leaves the target epic unchanged when target_epic_id is omitted" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    epic = Factories.epic(user: user, repository: repository, title: "Existing Epic")
    proposal = chat.proposals.create!(
      slug: "auth-map",
      title: "Map auth",
      body: "Map it.",
      repository: repository,
      kind: "job",
      target_epic: epic
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      proposal: { title: "Map auth", body: "Map it.", dependency_slugs: [] }
    }

    expect(response).to have_http_status(:ok)
    expect(proposal.reload.target_epic_id).to eq(epic.id)
    expect(parse_body.dig("proposal", "target_epic_id")).to eq(epic.id)
  end

  it "rejects updates to confirmed proposals" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = ChatProposal.create!(chat_session: chat, slug: "build-ui", title: "Build UI", body: "Body.", state: "confirmed")

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      proposal: { title: "Updated", body: "Body.", dependency_slugs: [] }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.proposal_inactive"))
    expect(proposal.reload.title).to eq("Build UI")
  end

  it "does not allow another user to update a proposal" do
    sign_in_as(Factories.user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = ChatProposal.create!(chat_session: chat, slug: "build-ui", title: "Build UI", body: "Body.")

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      proposal: { title: "Updated", body: "Body.", dependency_slugs: [] }
    }

    expect(response).to have_http_status(:not_found)
  end

  it "updates media_ids on a proposed proposal" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = ChatProposal.create!(chat_session: chat, slug: "build-ui", title: "Build UI", body: "Body.")
    snapshot = Whiteboard::Snapshot.create!(
      chat_session: chat,
      name: "My snapshot",
      scene_json: { "elements" => [], "appState" => {} },
      snapshot_kind: "manual",
      element_count: 0
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      proposal: {
        title: "Build UI",
        body: "Body.",
        dependency_slugs: [],
        media_ids: [ "snapshot:#{snapshot.id}" ]
      }
    }

    expect(response).to have_http_status(:ok)
    expect(proposal.reload.media_ids).to eq([ "snapshot:#{snapshot.id}" ])
    expect(parse_body.dig("proposal", "media_ids")).to eq([ "snapshot:#{snapshot.id}" ])
  end

  it "clears media_ids on a proposed proposal when passed an empty array" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    snapshot = Whiteboard::Snapshot.create!(
      chat_session: chat,
      name: "My snapshot",
      scene_json: { "elements" => [], "appState" => {} },
      snapshot_kind: "manual",
      element_count: 0
    )
    proposal = ChatProposal.create!(
      chat_session: chat,
      slug: "build-ui",
      title: "Build UI",
      body: "Body.",
      media_ids: [ "snapshot:#{snapshot.id}" ]
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      proposal: { title: "Build UI", body: "Body.", dependency_slugs: [], media_ids: [] }
    }

    expect(response).to have_http_status(:ok)
    expect(proposal.reload.media_ids).to eq([])
  end

  describe "GET /api/v1/app/chats/:id/media" do
    it "returns snapshots and chat images for the chat session" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      snapshot = Whiteboard::Snapshot.create!(
        chat_session: chat,
        name: "Arch diagram",
        scene_json: { "elements" => [ { "id" => "e1", "type" => "rectangle" } ], "appState" => {} },
        snapshot_kind: "manual",
        element_count: 1
      )
      doc = Document.new(kind: "file", attachable: repository, user: user)
      doc.file.attach(io: StringIO.new("pixels"), filename: "diagram.png", content_type: "image/png")
      doc.save!
      ChatAttachment.create!(chat_session: chat, attachable: doc, suppress_header_broadcast: true)

      get "/api/v1/app/chats/#{chat.id}/media"

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["snapshots"]).to contain_exactly(
        include("id" => snapshot.id, "name" => "Arch diagram", "snapshot_kind" => "manual", "element_count" => 1)
      )
      expect(body["chat_images"]).to contain_exactly(
        include(
          "id" => doc.id,
          "filename" => "diagram.png",
          "content_type" => "image/png",
          "image_url" => "/api/v1/app/chats/#{chat.id}/media/chat_images/#{doc.id}/file",
          "thumbnail_url" => "/api/v1/app/chats/#{chat.id}/media/chat_images/#{doc.id}/thumbnail"
        )
      )
      expect(body.dig("pagination", "chat_images")).to include("offset" => 0, "limit" => 24, "has_more" => false, "next_offset" => nil)
    end

    it "serves chat image files through the chat-scoped media path" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      doc = Document.new(kind: "file", attachable: user, user: user)
      doc.file.attach(io: StringIO.new("pixels"), filename: "diagram.png", content_type: "image/png")
      doc.save!
      ChatAttachment.create!(chat_session: chat, attachable: doc, suppress_header_broadcast: true)

      get "/api/v1/app/chats/#{chat.id}/media/chat_images/#{doc.id}/file"

      expect(response).to have_http_status(:ok)
      expect(response.body).to eq("pixels")
      expect(response.media_type).to eq("image/png")
      expect(response.headers["Cache-Control"]).to include("private", "max-age=31536000", "immutable")
    end

    it "serves a resized thumbnail separately from the full-size image" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      png = Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
      doc = Document.new(kind: "file", attachable: user, user: user)
      doc.file.attach(io: StringIO.new(png), filename: "pixel.png", content_type: "image/png")
      doc.save!
      ChatAttachment.create!(chat_session: chat, attachable: doc, suppress_header_broadcast: true)

      get "/api/v1/app/chats/#{chat.id}/media/chat_images/#{doc.id}/thumbnail"

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("image/png")
      expect(response.body).to be_present
    end

    # Regression: a thumbnail whose variant was recorded but whose file never
    # reached storage could not be served again.
    it "regenerates a thumbnail whose recorded variant is missing from storage" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      png = Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
      doc = Document.new(kind: "file", attachable: user, user: user)
      doc.file.attach(io: StringIO.new(png), filename: "pixel.png", content_type: "image/png")
      doc.save!
      ChatAttachment.create!(chat_session: chat, attachable: doc, suppress_header_broadcast: true)
      lost = doc.file.variant(resize_to_limit: [ 480, 480 ]).processed
      ActiveStorage::Blob.service.delete(lost.key)

      get "/api/v1/app/chats/#{chat.id}/media/chat_images/#{doc.id}/thumbnail"

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("image/png")
    end

    it "does not return the original file as a thumbnail for non-variable images" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      doc = Document.new(kind: "file", attachable: user, user: user)
      doc.file.attach(io: StringIO.new('<svg xmlns="http://www.w3.org/2000/svg" width="960" height="960"></svg>'), filename: "diagram.svg", content_type: "image/svg+xml")
      doc.save!
      ChatAttachment.create!(chat_session: chat, attachable: doc, suppress_header_broadcast: true)

      get "/api/v1/app/chats/#{chat.id}/media"

      expect(response).to have_http_status(:ok)
      expect(parse_body["chat_images"]).to eq([])

      get "/api/v1/app/chats/#{chat.id}/media/chat_images/#{doc.id}/thumbnail"

      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("<svg")

      get "/api/v1/app/chats/#{chat.id}/media/chat_images/#{doc.id}/file"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("<svg")
    end

    it "paginates chat images and typed artifacts independently" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      25.times do |index|
        doc = Document.new(kind: "file", attachable: user, user: user, content_type: "image/png")
        doc.file.attach(io: StringIO.new("pixels-#{index}"), filename: "image-#{index}.png", content_type: "image/png")
        doc.save!
        ChatAttachment.create!(chat_session: chat, attachable: doc, suppress_header_broadcast: true)
      end
      chat.set_artifact!("typed_artifacts", 25.times.map { |index| { "type" => "table_#{index}", "title" => "Table #{index}", "payload" => { "rows" => [ index ] } } })

      get "/api/v1/app/chats/#{chat.id}/media"

      first_page = parse_body
      expect(first_page["chat_images"].length).to eq(24)
      expect(first_page["typed_artifacts"].length).to eq(24)
      expect(first_page.dig("pagination", "chat_images")).to include("has_more" => true, "next_offset" => 24)
      expect(first_page.dig("pagination", "typed_artifacts")).to include("has_more" => true, "next_offset" => 24)
      expect(first_page["typed_artifacts"]).to all(satisfy { |entry| !entry.key?("payload") })

      get "/api/v1/app/chats/#{chat.id}/media", params: { chat_images_offset: 24, typed_artifacts_offset: 24 }

      second_page = parse_body
      expect(second_page["chat_images"].length).to eq(1)
      expect(second_page["typed_artifacts"].length).to eq(1)
      expect(second_page.dig("pagination", "chat_images", "has_more")).to be(false)
      expect(second_page.dig("pagination", "typed_artifacts", "has_more")).to be(false)
    end

    it "does not materialize inline chat image attachments during the GET" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      create_legacy_inline_attachment_message(
        chat,
        text: "Screenshot attached.",
        attachments: [
          { "name" => "bug-report-viewport.png", "mime_type" => "image/png", "data" => Base64.strict_encode64("png-bytes") }
        ]
      )

      expect {
        get "/api/v1/app/chats/#{chat.id}/media"
      }.not_to change { [ Document.count, ChatAttachment.count ] }

      expect(response).to have_http_status(:ok)
      expect(parse_body["chat_images"]).to eq([])
      expect(chat.messages.sole.reload.content.dig("attachments", 0, "data")).to be_present
    end

    it "excludes non-image documents from chat_images" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      pdf_doc = Document.new(kind: "file", attachable: user, user: user)
      pdf_doc.file.attach(io: StringIO.new("%PDF"), filename: "brief.pdf", content_type: "application/pdf")
      pdf_doc.save!
      ChatAttachment.create!(chat_session: chat, attachable: pdf_doc, suppress_header_broadcast: true)

      get "/api/v1/app/chats/#{chat.id}/media"

      expect(response).to have_http_status(:ok)
      expect(parse_body["chat_images"]).to eq([])
    end

    it "sets whiteboard_has_unsaved_content true when whiteboard has elements and no manual snapshot since last edit" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      whiteboard = chat.create_whiteboard!(
        scene_json: { "elements" => [ { "id" => "e1", "type" => "ellipse" } ] }
      )
      whiteboard.update_columns(last_edited_at: Time.current)

      get "/api/v1/app/chats/#{chat.id}/media"

      expect(response).to have_http_status(:ok)
      expect(parse_body["whiteboard_has_unsaved_content"]).to be(true)
    end

    it "sets whiteboard_has_unsaved_content false when whiteboard is empty" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      chat.create_whiteboard!(scene_json: { "elements" => [] })

      get "/api/v1/app/chats/#{chat.id}/media"

      expect(response).to have_http_status(:ok)
      expect(parse_body["whiteboard_has_unsaved_content"]).to be(false)
    end

    it "sets whiteboard_has_unsaved_content false when a manual snapshot was taken after the last edit" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      whiteboard = chat.create_whiteboard!(
        scene_json: { "elements" => [ { "id" => "e1", "type" => "rectangle" } ] }
      )
      whiteboard.update_columns(last_edited_at: 1.hour.ago)
      Whiteboard::Snapshot.create!(
        chat_session: chat,
        name: "Saved",
        scene_json: { "elements" => [] },
        snapshot_kind: "manual",
        element_count: 0
      )

      get "/api/v1/app/chats/#{chat.id}/media"

      expect(response).to have_http_status(:ok)
      expect(parse_body["whiteboard_has_unsaved_content"]).to be(false)
    end

    it "returns 404 for another user's chat" do
      sign_in_as(Factories.user)
      chat = ChatSession.create!(user: user, repository: repository)

      get "/api/v1/app/chats/#{chat.id}/media"

      expect(response).to have_http_status(:not_found)
    end

    context "with the syrus-rails plugin registered" do
      it "includes renderer_type for a submitted rails_schema_erd typed artifact" do
        registered_before = Syrus::PluginRegistry.registered_names.include?("syrus-rails")

        begin
          unless registered_before
            Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
              name:    "syrus-rails",
              version: "0.1.0",
              provides: { artifact_renderer: [ SyrusRails::SchemaErdRenderer, SyrusRails::MigrationDiffRenderer ] }
            )
          end

          sign_in_as(user)
          chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
          Mcp::Tools::SubmitArtifactTool.call(
            type:    "rails_schema_erd",
            title:   "Schema ERD",
            payload: { "tables" => [ { "name" => "users", "columns" => [] } ] },
            server_context: { chat_session: chat }
          )

          get "/api/v1/app/chats/#{chat.id}/media"

          expect(response).to have_http_status(:ok)
          entry = parse_body["typed_artifacts"].find { |e| e["type"] == "rails_schema_erd" }
          expect(entry).to be_present
          expect(entry["renderer_type"]).to eq("erd_diagram")
          expect(entry).not_to have_key("payload")

          get "/api/v1/app/chats/#{chat.id}/media/typed_artifacts/rails_schema_erd"

          expect(response).to have_http_status(:ok)
          expect(parse_body.dig("typed_artifact", "payload", "tables")).to eq([ { "name" => "users", "columns" => [] } ])
        ensure
          Syrus::PluginRegistry.reset! unless registered_before
        end
      end
    end
  end

  it "searches proposals in the current chat and excludes the edited proposal" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    editing = ChatProposal.create!(chat_session: chat, slug: "api-map", title: "Map API", body: "Editing.")
    match = ChatProposal.create!(chat_session: chat, slug: "api-build", title: "Build API", body: "Match.")
    ChatProposal.create!(chat_session: chat, slug: "ui-build", title: "Build UI", body: "No match.")
    other_chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    ChatProposal.create!(chat_session: other_chat, slug: "api-other", title: "Other API", body: "Wrong chat.")

    get "/api/v1/app/chats/#{chat.id}/proposals/search", params: { q: "api", exclude_id: editing.id }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("proposals")).to contain_exactly(
      include("id" => match.id, "slug" => "api-build", "title" => "Build API", "job_target" => true)
    )
  end

  it "returns tool calls as raw chronological messages for frontend rendering" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    first_call = chat.messages.create!(role: "tool_use", tool_name: "Read", content: { "input" => { "file_path" => "a.py" } })
    first_result = chat.messages.create!(role: "tool_result", tool_name: "Read", content: { "result" => [ { "type" => "text", "text" => "first" } ] })
    second_call = chat.messages.create!(role: "tool_use", tool_name: "Read", content: { "input" => { "file_path" => "b.py" } })
    second_result = chat.messages.create!(role: "tool_result", tool_name: "Read", content: { "result" => [ { "type" => "text", "text" => "second" } ] })

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["messages"].map { |message| message.fetch("id") }).to eq(
      [ first_call.id, first_result.id, second_call.id, second_result.id ]
    )
    expect(parse_body["messages"].first).to include(
      "type" => "message",
      "role" => "tool_use",
      "tool_name" => "Read",
      "content" => { "input" => { "file_path" => "a.py" } }
    )
    expect(parse_body["messages"].second).to include(
      "type" => "message",
      "role" => "tool_result",
      "tool_name" => "Read",
      "content" => { "result" => [ { "type" => "text", "text" => "first" } ] }
    )
  end

  it "returns raw system messages and proposal card data" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = ChatProposal.create!(
      chat_session: chat,
      slug: "auth-map",
      title: "Map auth flow",
      body: "Trace the auth flow."
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })
    chat.messages.create!(
      role: "system",
      content: {
        "text" => "[result] subtype=success, is_error=false, turns=4, duration_ms=170223, total_cost_usd=0.37236969999999997"
      }
    )

    get "/api/v1/app/chats/#{chat.id}"

    proposal_message = parse_body["messages"].first
    expect(proposal_message.dig("proposal", "title")).to eq("Map auth flow")
    expect(proposal_message.dig("proposal")).not_to have_key("confirm_path")
    expect(proposal_message.dig("proposal")).not_to have_key("reject_path")
    expect(proposal_message.fetch("proposal")).not_to have_key("app_confirm_path")
    system_message = parse_body["messages"].second
    expect(system_message).to include(
      "role" => "system",
      "text" => "[result] subtype=success, is_error=false, turns=4, duration_ms=170223, total_cost_usd=0.37236969999999997"
    )
    expect(system_message).not_to have_key("system")
  end

  it "returns the Epic detail path for confirmed Epic proposals" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    epic = Factories.epic(user: user, repository: repository, title: "Raise the forum")
    proposal = ChatProposal.create!(
      chat_session: chat,
      repository: repository,
      epic: epic,
      kind: "epic",
      state: "confirmed",
      slug: "raise-the-forum",
      title: "Raise the forum",
      body: "Let the forum stand."
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Epic proposal confirmed." })

    get "/api/v1/app/chats/#{chat.id}"

    proposal_payload = parse_body["messages"].first.fetch("proposal")
    expect(proposal_payload["materialized"]).to include("kind" => "epic", "epic_id" => epic.id)
    # Epic state + state-change path so the chat can offer a "Start" action.
    expect(proposal_payload["materialized_epic_state"]).to eq(epic.state)
    expect(proposal_payload["materialized_epic_state_path"]).to eq("/api/v1/app/epics/#{epic.id}/state")
  end

  it "creates a manual bookmark through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    message = chat.messages.create!(role: "assistant", content: { "text" => "Build aqueducts." })

    expect {
      post "/api/v1/app/chats/#{chat.id}/bookmarks", params: { message_id: message.id, chat_bookmark: { label: "Aqueducts" } }
    }.to change(ChatBookmark, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Bookmarked Aqueducts.")
    get "/api/v1/app/chats/#{chat.id}/bookmarks"

    expect(parse_body["bookmarks"]).to contain_exactly(include("label" => "Aqueducts", "chat_message_id" => message.id, "anchor_message_id" => message.id))
  end

  it "creates a topic bookmark on the latest message through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    chat.messages.create!(role: "user", content: { "text" => "Earlier context." })
    latest = chat.messages.create!(role: "assistant", content: { "text" => "Plan aqueduct arches." })

    expect {
      post "/api/v1/app/chats/#{chat.id}/bookmarks", params: { chat_bookmark: { label: "Arch plan", kind: "topic" } }
    }.to change(ChatBookmark.topic, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Bookmarked Arch plan.")
    get "/api/v1/app/chats/#{chat.id}/bookmarks"

    expect(parse_body["bookmarks"]).to contain_exactly(include("label" => "Arch plan", "chat_message_id" => latest.id, "anchor_message_id" => latest.id))
  end

  it "rejects bookmarking a soft-deleted message through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    message = chat.messages.create!(role: "assistant", content: { "text" => "Cleared context." }, deleted_at: Time.current)

    expect {
      post "/api/v1/app/chats/#{chat.id}/bookmarks", params: { message_id: message.id, chat_bookmark: { label: "Hidden" } }
    }.not_to change(ChatBookmark, :count)

    expect(response).to have_http_status(:not_found)
  end

  it "pins a message through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    message = chat.messages.create!(role: "assistant", content: { "text" => "Build aqueducts." })

    expect {
      post "/api/v1/app/chats/#{chat.id}/pins", params: { message_id: message.id }
    }.to change(ChatMessagePin, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Message pinned.")
    get "/api/v1/app/chats/#{chat.id}/pins"

    expect(parse_body["pins"]).to contain_exactly(include("chat_message_id" => message.id, "text" => "Build aqueducts.", "role" => "assistant"))
    expect(parse_body["pins"].first["created_at"]).to be_present
  end

  it "rejects pinning a non-pinnable message through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    message = chat.messages.create!(role: "system", content: { "text" => "Session context." })

    expect {
      post "/api/v1/app/chats/#{chat.id}/pins", params: { message_id: message.id }
    }.not_to change(ChatMessagePin, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.message_not_pinnable"))
  end

  it "unpins a message through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    message = chat.messages.create!(role: "assistant", content: { "text" => "Build aqueducts." })
    message.pins.create!

    expect {
      delete "/api/v1/app/chats/#{chat.id}/pins/#{message.id}"
    }.to change(ChatMessagePin, :count).by(-1)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Message unpinned.")
    expect(parse_body["pins"]).to eq([])
  end

  it "does not expose manual chat relationship attachment mutation endpoints" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)

    expect {
      post "/api/v1/app/chats/#{chat.id}/attachments", params: { attachable_type: "Repository", attachable_id: repository.id }
    }.not_to change(ChatAttachment, :count)

    expect(response).to have_http_status(:bad_request)
    attachment = chat.chat_attachments.create!(attachable: repository)
    expect {
      delete "/api/v1/app/chats/#{chat.id}/attachments/#{attachment.id}"
    }.not_to change(ChatAttachment, :count)

    expect(response).to have_http_status(:not_found)
  end

  it "lists open preview panels and closes them through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["preview_panels"]).to contain_exactly(include(
      "id" => panel.id,
      "title" => "Layout mockup",
      "file_count" => 1,
      "app_close_path" => "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}",
      "app_export_path" => "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}/export"
    ))
    expect(parse_body["preview_panels"].first["url"]).to include("preview-panel-#{panel.id}.")

    delete "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Layout mockup closed.")
    expect(parse_body["preview_panels"]).to eq([])
    expect(panel.reload.state).to eq("closed")
  end

  it "lists only the current preview panel version with its id" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "index.html" => "<p>v1</p>" })
    first_version_id = panel.current_version.id
    PreviewPanel::Service.new(panel).update!(files: { "index.html" => "<p>v2</p>" })
    second_version_id = panel.reload.current_version.id

    get "/api/v1/app/chats/#{chat.id}"

    panel_payload = parse_body["preview_panels"].first
    expect(panel_payload["current_version_id"]).to eq(second_version_id)
    expect(panel_payload["versions"].map { |v| v["id"] }).to eq([ second_version_id ])
    expect(panel_payload["file_count"]).to eq(1)
    expect(panel_payload["entry_path"]).to eq("index.html")
    expect(panel_payload["entry_viewer_kind"]).to eq("html")
  end

  it "includes entry metadata for each preview panel version" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "notes.md" => "# Notes" }, entry_file: "notes.md")

    get "/api/v1/app/chats/#{chat.id}"

    panel_payload = parse_body["preview_panels"].first
    expect(panel_payload).to include(
      "app_file_base_path" => "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}/files",
      "entry_path" => "notes.md",
      "entry_content_type" => "text/markdown",
      "entry_viewer_kind" => "markdown"
    )
    expect(panel_payload["versions"].first).to include(
      "entry_path" => "notes.md",
      "entry_content_type" => "text/markdown",
      "entry_viewer_kind" => "markdown"
    )
  end

  it "serves preview panel files through the app origin" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "notes.md" => "# Notes" }, entry_file: "notes.md")

    get "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}/files/notes.md"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("content" => "# Notes", "binary" => false, "content_type" => "text/markdown")
  end

  it "serves Markdown preview panel files as text even when Marcel reports octet-stream" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "notes.mkdn" => "# Notes" }, entry_file: "notes.mkdn")

    get "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}/files/notes.mkdn"

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include("content" => "# Notes", "binary" => false)
  end

  it "serves raw preview panel files through the app origin" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "diagram.svg" => "<svg></svg>" }, entry_file: "diagram.svg")

    get "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}/files/diagram.svg", params: { raw: "1" }

    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Type"]).to eq("image/svg+xml")
    expect(response.headers["Content-Disposition"]).to include("attachment")
    expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
    expect(response.headers["Content-Security-Policy"]).to eq("sandbox")
    expect(response.body).to eq("<svg></svg>")
  end

  it "exports the current preview panel version as a zip" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(
      chat_session: chat,
      title: "Layout mockup",
      files: { "index.html" => "<p>hi</p>", "css/app.css" => "body{}" }
    )

    get "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}/export"

    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Type"]).to eq("application/zip")
    expect(response.headers["Content-Disposition"]).to include("attachment")

    Zip::File.open_buffer(response.body) do |zip|
      expect(zip.map(&:name)).to contain_exactly("index.html", "css/app.css")
      expect(zip.read("index.html")).to eq("<p>hi</p>")
      expect(zip.read("css/app.css")).to eq("body{}")
    end
  end

  it "exports an older preview panel version when a version id is given" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "index.html" => "<p>v1</p>" })
    first_version_id = panel.current_version.id
    PreviewPanel::Service.new(panel).update!(files: { "index.html" => "<p>v2</p>" })

    get "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}/export", params: { v: first_version_id }

    expect(response).to have_http_status(:ok)
    Zip::File.open_buffer(response.body) do |zip|
      expect(zip.read("index.html")).to eq("<p>v1</p>")
    end
  end

  it "404s exporting a preview panel version id that does not belong to the panel" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })
    other_panel = PreviewPanel::Service.open!(chat_session: chat, title: "Other", files: { "index.html" => "<p>other</p>" })

    get "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}/export", params: { v: other_panel.current_version.id }

    expect(response).to have_http_status(:not_found)
  end

  it "defaults a new preview panel to private in the chat payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })

    get "/api/v1/app/chats/#{chat.id}"

    panel_payload = parse_body["preview_panels"].first
    expect(panel_payload["visibility"]).to eq("private")
    expect(panel_payload["app_visibility_path"]).to eq("/api/v1/app/chats/#{chat.id}/preview_panels/#{panel_payload["id"]}")
    expect(panel_payload["app_token_path"]).to eq("/api/v1/app/chats/#{chat.id}/preview_panels/#{panel_payload["id"]}/token")
  end

  it "switches a preview panel's visibility through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })

    patch "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}", params: { visibility: "public" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Layout mockup is now public.")
    expect(parse_body["preview_panels"].first["visibility"]).to eq("public")
    expect(panel.reload.visibility).to eq("public")
  end

  it "rejects an unknown preview panel visibility value" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })

    patch "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}", params: { visibility: "unlisted" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(panel.reload.visibility).to eq("private")
  end

  it "mints a preview panel access token for a private panel" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })

    post "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}/token"

    expect(response).to have_http_status(:ok)
    expect(parse_body["expires_in"]).to eq(PreviewPanel::AccessToken::TTL.to_i)
    expect(PreviewPanel::AccessToken.panel_id_for(parse_body["token"])).to eq(panel.id)
    sid = PreviewPanel::AccessToken.session_id_for(parse_body["token"])
    expect(parse_body["url"]).to eq("http://preview-panel-#{panel.id}-#{sid}.lvh.me")
  end

  it "mints a session token for a public panel" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })
    PreviewPanel::Service.new(panel).update_visibility!("public")

    post "/api/v1/app/chats/#{chat.id}/preview_panels/#{panel.id}/token"

    expect(response).to have_http_status(:ok)
    expect(parse_body["token"]).to be_present
  end

  it "404s minting a preview panel access token for a chat the user cannot access" do
    other_user = Factories.user
    other_chat = ChatSession.create!(user: other_user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: other_chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })
    sign_in_as(user)

    post "/api/v1/app/chats/#{other_chat.id}/preview_panels/#{panel.id}/token"

    expect(response).to have_http_status(:not_found)
  end

  it "lets a user-level read-only chat share viewer mint a preview token while other chat mutations stay forbidden" do
    owner = Factories.user
    shared_chat = ChatSession.create!(user: owner, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: shared_chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })
    shared_chat.chat_shares.create!(target: user, shared_by_user: owner)
    sign_in_as(user)

    post "/api/v1/app/chats/#{shared_chat.id}/preview_panels/#{panel.id}/token"

    expect(response).to have_http_status(:ok)
    expect(PreviewPanel::AccessToken.panel_id_for(parse_body["token"])).to eq(panel.id)

    patch "/api/v1/app/chats/#{shared_chat.id}/preview_panels/#{panel.id}", params: { visibility: "public" }
    expect(response).to have_http_status(:forbidden)
  end

  it "mints an access token via a valid shared-chat token for a chat the user does not otherwise have access to" do
    other_user = Factories.user
    other_chat = ChatSession.create!(user: other_user, share_token: SecureRandom.uuid, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: other_chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })
    sign_in_as(user)

    post "/api/v1/app/chats/#{other_chat.id}/preview_panels/#{panel.id}/token", params: { share_token: other_chat.share_token }

    expect(response).to have_http_status(:ok)
    expect(PreviewPanel::AccessToken.panel_id_for(parse_body["token"])).to eq(panel.id)
  end

  it "serves a shared chat's mockup panels with share-token paths a viewer can use to open them" do
    other_chat = ChatSession.create!(user: Factories.user, share_token: SecureRandom.uuid, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: other_chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })
    sign_in_as(user)

    get "/api/v1/app/shared_chats/#{other_chat.share_token}"

    shared_panel = parse_body.fetch("preview_panels").fetch(0)
    expect(shared_panel["id"]).to eq(panel.id)
    expect(shared_panel["app_token_path"]).to eq("/api/v1/app/chats/#{other_chat.id}/preview_panels/#{panel.id}/token?share_token=#{other_chat.share_token}")

    post shared_panel["app_token_path"]
    expect(response).to have_http_status(:ok)

    get "#{shared_panel["app_file_base_path"]}/index.html", params: { share_token: other_chat.share_token, raw: 1 }
    expect(response).to have_http_status(:ok)

    get "#{shared_panel["app_file_base_path"]}/index.html", params: { share_token: "wrong-token", raw: 1 }
    expect(response).to have_http_status(:not_found)
  end

  it "404s minting an access token with an incorrect shared-chat token" do
    other_user = Factories.user
    other_chat = ChatSession.create!(user: other_user, share_token: SecureRandom.uuid, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: other_chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })
    sign_in_as(user)

    post "/api/v1/app/chats/#{other_chat.id}/preview_panels/#{panel.id}/token", params: { share_token: "wrong-token" }

    expect(response).to have_http_status(:not_found)
  end

  it "includes plugin-registered workspace tabs in the chat payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["workspace_tabs"]).to contain_exactly(
      include(
        "id" => "whiteboard.canvas",
        "component" => "whiteboard/WhiteboardTab",
        "label_key" => "whiteboard:tab_whiteboard"
      )
    )
  end

  it "serves an https preview panel URL when the request itself is https" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, last_message_at: Time.current)
    panel = PreviewPanel::Service.open!(chat_session: chat, title: "Layout mockup", files: { "index.html" => "<p>hi</p>" })

    get "/api/v1/app/chats/#{chat.id}", headers: { "HTTPS" => "on" }

    expect(response).to have_http_status(:ok)
    expect(parse_body["preview_panels"].first["url"]).to eq("https://preview-panel-#{panel.id}.lvh.me")
  end

  it "renames a chat through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Old title", last_message_at: Time.current)

    patch "/api/v1/app/chats/#{chat.id}/rename", params: { chat: { title: "Canal review" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.title).to eq("Canal review")
    expect(parse_body["message"]).to eq("Chat renamed.")
    expect(parse_body.dig("chat", "title")).to eq("Canal review")
    expect(parse_body).not_to have_key("messages")
  end

  it "requests a kill for a running agent process when stopping a chat" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Active turn", last_message_at: Time.current)
    message = chat.messages.create!(role: "user", content: { "text" => "Keep working." })
    chat.begin_turn_for!(message)
    process = SpawnedProcess.create!(
      kind: "agent",
      command: "claude --print",
      workdir: chat.workspace_root.to_s,
      hostname: "worker-1",
      started_at: Time.current,
      pid: 1234,
      chat_session: chat,
      resource_attribution: { "chat_turn_message_id" => message.id }
    )

    post "/api/v1/app/chats/#{chat.id}/stop"

    expect(response).to have_http_status(:ok)
    expect(chat.reload.stop_requested_at).to be_present
    expect(process.reload.kill_requested_at).to be_present
    expect(process.kill_requested_by_user).to eq(user)
    expect(parse_body["message"]).to eq("Stop requested.")
    expect(parse_body.dig("chat", "stop_requested_at")).to be_present
  end

  it "reconciles a stop immediately when no chat agent process is live" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Already stopped", last_message_at: Time.current)
    chat.messages.create!(role: "user", content: { "text" => "Please stop" })

    post "/api/v1/app/chats/#{chat.id}/stop"

    expect(response).to have_http_status(:ok)
    expect(chat.reload.stop_requested_at).to be_nil
    expect(chat.messages.order(:created_at).pluck(:role, :content)).to include(
      [ "system", { "text" => "Cancelled by operator." } ]
    )
    expect(parse_body["message"]).to eq("Stop requested.")
    expect(parse_body.dig("chat", "stop_requested_at")).to be_nil
    expect(parse_body.dig("chat", "turn_in_flight")).to eq(false)
  end

  it "soft-deletes chat messages and hard-deletes queued messages through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Keep title", last_message_at: Time.current, stop_requested_at: Time.current)
    message = chat.messages.create!(role: "user", content: { "text" => "Start" })
    chat.chat_queued_messages.create!(content: { "text" => "Next" })

    expect {
      delete "/api/v1/app/chats/#{chat.id}/messages"
    }.to change { ChatMessage.active.count }.by(-1)
      .and change(ChatQueuedMessage, :count).by(-1)

    expect(response).to have_http_status(:ok)
    expect(chat.reload.title).to eq("Keep title")
    expect(chat.last_message_at).to be_nil
    expect(chat.stop_requested_at).to be_nil
    expect(parse_body["message"]).to eq("Chat history cleared.")
    expect(parse_body["messages"]).to eq([])
    expect(parse_body["queued_messages"]).to eq([])

    # The message row survives soft-deletion instead of being destroyed.
    expect(ChatMessage.count).to eq(1)
    expect(message.reload.deleted_at).to be_present
    expect(message.deleted_by_user).to eq(user)
  end

  it "invalidates context checkpoints when clearing chat history" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Clear compacted history")
    message = chat.messages.create!(role: "user", content: { "text" => "Compacted secret" })
    chat.context_checkpoints.create!(
      compacted_through_message_id: message.id,
      source_message_count: 1,
      summary_version: 1,
      summary: "user ##{message.id}: Compacted secret"
    )

    expect {
      delete "/api/v1/app/chats/#{chat.id}/messages"
    }.to change { chat.context_checkpoints.count }.from(1).to(0)

    expect(response).to have_http_status(:ok)
    expect(ChatContextCompactor.context_messages_for(chat.reload).to_a).to be_empty
  end

  it "removes materialized inline image documents when clearing chat history" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    stored = create_stored_attachment(chat, name: "cleared.png", mime_type: "image/png", bytes: "png-bytes")
    chat.messages.create!(
      role: "user",
      content: { "text" => "Clear this screenshot.", "attachments" => [ { "id" => stored.id } ] }
    )
    ChatMediaLibrary.materialize_inline_images!(chat)
    document = chat.reload.attached_repository_documents.sole

    expect {
      delete "/api/v1/app/chats/#{chat.id}/messages"
    }.to change(Document, :count).by(-1)
      .and change(ChatAttachment.where(chat_session: chat, attachable_type: "Document"), :count).by(-1)

    expect(response).to have_http_status(:ok)
    expect(Document.exists?(document.id)).to eq(false)
    expect(chat.reload.attached_repository_documents).to be_empty
  end

  it "excludes soft-deleted messages from the chat UI payload after clearing" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Keep title", last_message_at: Time.current)
    chat.messages.create!(role: "user", content: { "text" => "Start" })

    delete "/api/v1/app/chats/#{chat.id}/messages"
    expect(response).to have_http_status(:ok)

    chat.messages.create!(role: "user", content: { "text" => "After clearing" })

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    messages = parse_body["messages"]
    expect(messages.map { |m| m.fetch("text") }).to eq([ "After clearing" ])
  end

  it "confirms and rejects proposals through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    confirmed = chat.proposals.create!(slug: "auth-map", title: "Map auth", body: "Map it.")
    rejected = chat.proposals.create!(slug: "cleanup", title: "Clean up", body: "Sweep it.")
    chat.messages.create!(role: "assistant", proposal: confirmed, content: { "text" => "Proposal proposed." })
    chat.messages.create!(role: "assistant", proposal: rejected, content: { "text" => "Another proposal." })

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{confirmed.id}/confirm"
    }.to change(Job, :count).by(1)
      .and change { chat.messages.reload.where(role: "system").count }.by(1)
      .and change { chat.messages.reload.where(role: "user").count }.by(0)
      .and have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Proposal confirmed and filed as #{confirmed.reload.job.slug}.")
    expect(parse_body).to include("proposal", "messages")
    expect(parse_body).not_to include("chat", "recent_chats", "attachment_groups")
    expect(parse_body["pending_proposal_count"]).to eq(1)
    expect(confirmed.reload).to be_confirmed
    expect(parse_body.dig("proposal", "materialized")).to include("kind" => "job", "job_id" => confirmed.reload.job.id)
    expect(parse_body.dig("messages", 0, "text")).to eq(%(Proposal confirmed. #{confirmed.job.slug} "Map auth" was created.))
    confirmation_message = chat.messages.where(role: "system").order(:created_at, :id).last
    expect(confirmation_message).to have_attributes(role: "system", proposal_id: nil)
    expect(confirmation_message.proposal_id).to be_nil
    expect(confirmation_message.content).to eq(
      "text" => %(Proposal confirmed. #{confirmed.job.slug} "Map auth" was created.),
      "source" => "proposal_notification",
      "outcome" => "confirmed",
      "acknowledgment" => "Confirmed #{confirmed.job.slug}."
    )
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, confirmation_message.id)

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{rejected.id}/reject"
    }.to change { chat.messages.reload.where(role: "system").count }.by(1)
      .and change { chat.messages.reload.where(role: "user").count }.by(0)
      .and have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Proposal rejected.")
    expect(parse_body).to include("proposal", "messages")
    expect(parse_body).not_to include("chat", "recent_chats", "attachment_groups")
    expect(parse_body.dig("proposal", "state")).to eq("rejected")
    expect(parse_body["pending_proposal_count"]).to eq(0)
    expect(rejected.reload).to be_rejected
    rejection_message = chat.messages.where(role: "system").order(:created_at, :id).last
    expect(rejection_message).to have_attributes(role: "system", proposal_id: nil)
    expect(rejection_message.proposal_id).to be_nil
    expect(rejection_message.content).to eq(
      "text" => %(Proposal rejected. "Clean up" was discarded.),
      "source" => "proposal_notification",
      "outcome" => "rejected",
      "acknowledgment" => "Rejected proposal cleanup."
    )
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, rejection_message.id)
  end

  it "confirms an owner-chat proposal and notifies its delegated response chat" do
    sign_in_as(user)
    owner_chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    response_chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = owner_chat.proposals.create!(
      slug: "delegated-auth-map", title: "Map delegated auth", body: "Map it.",
      response_chat_session: response_chat
    )
    owner_chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    expect {
      post "/api/v1/app/chats/#{owner_chat.id}/proposals/#{proposal.id}/confirm"
    }.to change(Job, :count).by(1)
      .and change { owner_chat.messages.reload.where(role: "system").count }.by(1)
      .and change { response_chat.messages.reload.where(role: "system").count }.by(1)
      .and have_enqueued_job(ChatTurnJob).with(response_chat.id, kind_of(Integer))

    response_message = response_chat.messages.where(role: "system").sole
    expect(response_message.content).to include(
      "source" => "proposal_notification",
      "outcome" => "confirmed",
      "acknowledgment" => "Confirmed #{proposal.reload.job.slug}."
    )
    expect(ChatTurnJob).not_to have_been_enqueued.with(owner_chat.id, kind_of(Integer))
  end

  it "confirms a backlog-routed direct proposal without creating initial workflow work" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    prerequisite = Factories.job_record(user: user, repository: repository, issue_number: 8)
    prerequisite.update_columns(state: "closed", closure_reason: "pr_merged", finished_at: Time.current)
    snapshot = Whiteboard::Snapshot.create!(
      chat_session: chat,
      name: "Mockup",
      scene_json: { "elements" => [], "appState" => {} },
      snapshot_kind: "manual",
      element_count: 0
    )
    proposal = chat.proposals.create!(
      slug: "hold-auth",
      title: "Hold auth",
      body: "Keep it for later.",
      kind: "job",
      depends_on_job_ids: [ prerequisite.id ],
      media_ids: [ "snapshot:#{snapshot.id}" ],
      route_to_backlog: true
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm", params: { route_to_backlog: true }
    }.to change(Job, :count).by(1)
      .and change(JobDependency, :count).by(1)
      .and change(Document, :count).by(1)
      .and change(Workflow, :count).by(0)
      .and change(Run, :count).by(0)

    expect(response).to have_http_status(:ok)
    job = proposal.reload.job
    expect(job).to be_backlog
    expect(job.owner_user).to eq(user)
    expect(chat.reload.attached_jobs).to include(job)
    expect(job.dependencies.first.depends_on_job).to eq(prerequisite)
    expect(job.job_attachments.first.source_url).to eq("snapshot:#{snapshot.id}")
    expect(parse_body.dig("proposal", "materialized", "job_state")).to eq("backlog")

    get "/api/v1/app/dashboard", params: { subject: "job", view: "kanban" }

    expect(response).to have_http_status(:ok)
    backlog_lane = parse_body.fetch("lanes").find { |lane| lane.fetch("key") == "backlog" }
    queued_lane = parse_body.fetch("lanes").find { |lane| lane.fetch("key") == "queued" }
    expect(backlog_lane.fetch("items").map { |item| item.fetch("id") }).to include(job.id)
    expect(queued_lane.fetch("items").map { |item| item.fetch("id") }).not_to include(job.id)

    SmartFolder.ensure_builtins_for_subject!(:job)
    folder = SmartFolder.find_builtin_by_attention("backlog")
    get "/api/v1/app/dashboard", params: { subject: "job", smart_folder_id: folder.id }

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("items").map { |item| item.fetch("id") }).to include(job.id)

    expect {
      post "/api/v1/app/jobs/#{job.id}/release_from_backlog", as: :json
    }.to change { job.reload.workflows.count }.from(0).to(1)
      .and change { job.runs.count }.from(0).to(1)
      .and have_enqueued_job(RunJob)

    expect(response).to have_http_status(:ok)
    expect(job.reload).to be_queued
  end

  it "confirms direct proposal implementation from explicit route params" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(
      slug: "ship-auth",
      title: "Ship auth",
      body: "Start it now.",
      kind: "job",
      route_to_backlog: true
    )
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm", params: { route_to_backlog: false }
    }.to change(Job, :count).by(1)
      .and change(Workflow, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(proposal.reload.route_to_backlog).to be(false)
    expect(proposal.job).not_to be_backlog
  end

  it "broadcasts update_proposal with the serialized proposal after confirming a proposal", :app_events do
    sign_in_as(user)
    allow(AppUserChannel).to receive(:broadcast_to).and_call_original
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(slug: "build-auth", title: "Build auth", body: "Do it.")
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm"

    expect(response).to have_http_status(:ok)
    expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_including(
      "type" => "updated",
      "resource" => "chat",
      "id" => chat.id,
      "changed" => [ "proposal" ],
      "payload" => hash_including(
        "action" => "update_proposal",
        "proposal_id" => proposal.id,
        "pending_proposal_count" => 0,
        "proposal" => hash_including("id" => proposal.id, "state" => "confirmed")
      )
    )).at_least(:once)
  end

  it "broadcasts update_proposal with the serialized proposal after rejecting a proposal", :app_events do
    sign_in_as(user)
    allow(AppUserChannel).to receive(:broadcast_to).and_call_original
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(slug: "build-auth", title: "Build auth", body: "Do it.")
    chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposal proposed." })

    post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/reject"

    expect(response).to have_http_status(:ok)
    expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_including(
      "type" => "updated",
      "resource" => "chat",
      "id" => chat.id,
      "changed" => [ "proposal" ],
      "payload" => hash_including(
        "action" => "update_proposal",
        "proposal_id" => proposal.id,
        "pending_proposal_count" => 0,
        "proposal" => hash_including("id" => proposal.id, "state" => "rejected")
      )
    )).at_least(:once)
  end

  it "records confirmed Epic bundle details in a system chat message" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(
      slug: "ship-auth",
      title: "Ship auth",
      body: "Group the auth work.",
      kind: "epic",
      repository: repository
    )
    schema = proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-schema",
      title: "Auth schema",
      body: "Add tables.",
      repository: repository
    )
    ui = proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-ui",
      title: "Auth UI",
      body: "Add screens.",
      repository: repository
    )
    ChatProposalDependency.create!(proposal: ui, depends_on: schema)

    post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm"

    expect(response).to have_http_status(:ok)
    expect(proposal.reload).to be_confirmed
    expect(schema.reload.job).to be_present
    expect(ui.reload.job).to be_present
    confirmation_message = chat.messages.where(role: "system").order(:created_at, :id).last
    expect(confirmation_message).to have_attributes(role: "system", proposal_id: nil)
    expect(confirmation_message.content.fetch("text")).to eq(
      "Proposal confirmed. Epic ##{proposal.epic.id} \"Ship auth\" was created. " \
      "Child jobs: #{schema.job.slug} \"Auth schema\", #{ui.job.slug} \"Auth UI\"."
    )
    expect(confirmation_message.content).to include(
      "source" => "proposal_notification",
      "outcome" => "confirmed",
      "acknowledgment" => "Confirmed #{proposal.epic.slug}."
    )
    expect(chat.messages.where(role: "user").count).to eq(0)
  end

  it "confirms an Epic proposal and starts implementing when start is requested" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(
      slug: "ship-auth",
      title: "Ship auth",
      body: "Group the auth work.",
      kind: "epic",
      repository: repository
    )
    schema = proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-schema",
      title: "Auth schema",
      body: "Add tables.",
      repository: repository
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm", params: { start: true }
    }.to change(Run, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(proposal.reload).to be_confirmed
    epic = proposal.epic
    expect(epic).to be_in_progress
    expect(epic.owner_user).to eq(user)
    job = schema.reload.job
    expect(job).to be_queued
    expect(job.runs.count).to eq(1)
    expect(parse_body["message"]).to eq(
      "Proposal confirmed and filed as #{epic.slug}. Epic started — ready child Jobs are dispatching."
    )
    confirmation_message = chat.messages.where(role: "system").order(:created_at, :id).last
    expect(confirmation_message.content.fetch("text")).to include("The Epic was started; ready child Jobs are dispatching.")
  end

  # Regression: every Workflow, Step and Run save during the confirm
  # recomputed its Job's event fields and chat status, so filing and starting
  # an Epic ran thousands of statements; production took 54 seconds.
  it "sends each child Job's rollup broadcast once when it confirms and starts an Epic", :app_events do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(slug: "ship-auth", title: "Ship auth", body: "Group the auth work.", kind: "epic", repository: repository)
    previous = nil
    3.times do |index|
      child = proposal.child_proposals.create!(chat_session: chat, slug: "auth-#{index}", title: "Auth #{index}", body: "Step #{index}.", repository: repository)
      ChatProposalDependency.create!(proposal: child, depends_on: previous) if previous
      previous = child
    end
    events = []
    allow(AppUserChannel).to receive(:broadcast_to).and_wrap_original do |original, recipient, event|
      events << event if recipient == user
      original.call(recipient, event)
    end

    post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm", params: { start: true }

    expect(response).to have_http_status(:ok)
    job_ids = proposal.reload.epic.jobs.pluck(:id)
    expect(job_ids.size).to eq(3)
    rollups = events.select { |event| event["type"] == "job.updated" && event.dig("payload", "fields") }
    expect(rollups.pluck("id")).to match_array(job_ids)
    status_updates = events.select { |event| event.dig("payload", "action") == "job_status_changed" }
    expect(status_updates.map { |event| event.dig("payload", "job_id") }).to match_array(job_ids)
  end

  # Regression: releasing each child saved it, and the save refreshed its Epic
  # through a different instance, which released every child again; each
  # release re-offered every child a start, and each offer routed a provider.
  # Confirming and starting a five-Job Epic took half a minute in production.
  it "starts only the first child and keeps provider routing work linear as an Epic grows" do
    sign_in_as(user)
    start_epic = lambda do |size|
      chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
      proposal = chat.proposals.create!(slug: "ship-auth", title: "Ship auth", body: "Group the auth work.", kind: "epic", repository: repository)
      previous = nil
      size.times do |index|
        child = proposal.child_proposals.create!(chat_session: chat, slug: "auth-#{index}", title: "Auth #{index}", body: "Step #{index}.", repository: repository)
        ChatProposalDependency.create!(proposal: child, depends_on: previous) if previous
        previous = child
      end

      queries = capture_sql do
        post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm", params: { start: true }
      end
      expect(response).to have_http_status(:ok)
      jobs = proposal.reload.epic.jobs.order(:id).to_a
      expect(jobs.size).to eq(size)
      expect(Run.where(job_id: jobs.map(&:id)).pluck(:job_id)).to eq([ jobs.first.id ])
      expect(jobs.map(&:agent_provider)).to all(be_present)
      expect(jobs.map(&:latest_workflow)).to all(have_attributes(agent_provider: be_present))
      queries
    end

    small = start_epic.call(2)
    large = start_epic.call(4)
    # Both sets fit in one batch. Releasing every sibling on each save
    # repeats the ordered child scan even when routing decisions are cached.
    child_scans = /FROM ["`]?jobs["`]? WHERE .*?epic_id.*?ORDER BY .*?LIMIT/i
    expect(large.grep(child_scans).size).to be <= small.grep(child_scans).size
    routing_reads = /FROM ["`]?provider_routing_rules\b/i
    expect(small.grep(routing_reads)).not_to be_empty
    expect(large.grep(routing_reads).size).to be <= 2 * small.grep(routing_reads).size
  end

  # Regression: confirming a Job proposal starts its Job, and the start's
  # admission check read one artifact row per other recent Workflow still
  # running, twice per start. Confirming a long chat's proposals one after
  # another therefore got slower with every Job the earlier confirms started.
  it "keeps the cost of confirming a Job proposal flat as earlier confirms start Jobs" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposals = Array.new(18) do |index|
      chat.proposals.create!(slug: "work-#{index}", title: "Work item #{index}", body: "Do item #{index}.", kind: "job").tap do |proposal|
        chat.messages.create!(role: "assistant", proposal: proposal, content: { "text" => "Proposed work item #{index}." })
      end
    end
    confirm = lambda do |proposal|
      metrics = capture_performance_budget { post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm" }
      expect(response).to have_http_status(:ok)
      expect(proposal.reload.job.workflows).to be_present
      metrics
    end

    # The first confirm also fills per-process caches; compare later ones.
    confirm.call(proposals.first)
    second = confirm.call(proposals.second)
    proposals[2..-2].each { |proposal| confirm.call(proposal) }
    last = confirm.call(proposals.last)

    expect(WorkUnit.where(state: WorkUnits::Ownership::RUNNABLE_STATES).count).to be >= proposals.size
    statements = ->(metrics) { metrics.fetch(:fingerprints).map { |fingerprint| fingerprint.gsub(/\((?:\?, )+\?\)/, "(?...)") }.tally }
    grown = statements.call(last).filter_map do |statement, count|
      extra = count - statements.call(second).fetch(statement, 0)
      "#{extra}x #{statement}" if extra.positive?
    end
    # The regression this guards added statements per earlier running Job (16
    # more by the 18th confirm). A handful of time-based cache refreshes
    # (features, plugin records) may land in either request, so allow headroom
    # well below that growth instead of pinning an exact count.
    expect(last.fetch(:sql_count)).to be <= second.fetch(:sql_count) + 6,
      "confirming the 18th proposal ran #{last.fetch(:sql_count)} statements, the 2nd #{second.fetch(:sql_count)}; more of:\n#{grown.join("\n")}"
  end

  it "rolls proposal filing back when a requested Epic start raises unexpectedly" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(
      slug: "ship-auth",
      title: "Ship auth",
      body: "Group the auth work.",
      kind: "epic",
      repository: repository
    )
    proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-schema",
      title: "Auth schema",
      body: "Add tables.",
      repository: repository
    )
    allow_any_instance_of(Epic).to receive(:start_implementing!).and_raise(RuntimeError, "boom")

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm", params: { start: true }
    }.to raise_error(RuntimeError, "boom")

    expect(proposal.reload).to be_proposed
    expect(proposal.epic).to be_nil
    expect(chat.messages.where(role: "system")).to be_empty
  end

  it "returns an actionable error and rolls proposal filing back when the Epic cannot start" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(slug: "ship-auth", title: "Ship auth", body: "Group the auth work.", kind: "epic", repository: repository)
    proposal.child_proposals.create!(chat_session: chat, slug: "auth-schema", title: "Auth schema", body: "Add tables.", repository: repository)
    allow_any_instance_of(Epic).to receive(:start_implementing!).and_raise(Epic::NotStartable, "Choose a confirmed child Job first.")

    post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm", params: { start: true }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("epic_not_startable")
    expect(parse_body.dig("error", "message")).to eq("Choose a confirmed child Job first.")
    expect(proposal.reload).to be_proposed
    expect(proposal.epic).to be_nil
    expect(chat.messages.where(role: "system")).to be_empty
  end

  it "confirms an Epic proposal without starting when start is absent" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(
      slug: "ship-auth",
      title: "Ship auth",
      body: "Group the auth work.",
      kind: "epic",
      repository: repository
    )
    child = proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-schema",
      title: "Auth schema",
      body: "Add tables.",
      repository: repository
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm"
    }.not_to change(Run, :count)

    expect(response).to have_http_status(:ok)
    expect(proposal.reload.epic).to be_ready
    expect(child.reload.job).to be_blocked_by_epic
  end

  it "confirms an Epic proposal to backlog without starting even when start is requested" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(slug: "hold-auth", title: "Hold auth", body: "Keep the complete bundle for later.", kind: "epic", repository: repository)
    first = proposal.child_proposals.create!(chat_session: chat, slug: "auth-schema", title: "Auth schema", body: "Add tables.", repository: repository)
    second = proposal.child_proposals.create!(chat_session: chat, slug: "auth-ui", title: "Auth UI", body: "Add screens.", repository: repository)
    ChatProposalDependency.create!(proposal: second, depends_on: first)

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm", params: { route_to_backlog: true, start: true }
    }.to change(Epic, :count).by(1)
      .and change(Job, :count).by(2)
      .and change(JobDependency, :count).by(1)
      .and change(Workflow, :count).by(0)
      .and change(Run, :count).by(0)

    expect(response).to have_http_status(:ok)
    expect(proposal.reload.route_to_backlog).to be(true)
    expect(proposal.epic).to be_backlog
    expect([ first.reload.job, second.reload.job ]).to all(be_blocked_by_epic)
    expect(second.job.dependencies.sole.depends_on_job).to eq(first.job)
    expect(chat.reload.attached_epics).to include(proposal.epic)
    expect(chat.attached_jobs).to contain_exactly(first.job, second.job)
  end

  it "returns an actionable validation error when confirming a nonlinear Epic proposal" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(
      slug: "ship-auth",
      title: "Ship auth",
      body: "Group the auth work.",
      kind: "epic",
      repository: repository
    )
    proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-schema",
      title: "Auth schema",
      body: "Add tables.",
      repository: repository
    )
    proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-ui",
      title: "Auth UI",
      body: "Add screens.",
      repository: repository
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm"
    }.not_to change(Epic, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
    expect(proposal.reload).to be_proposed
  end

  it "returns an actionable validation error when confirming a zero-child Epic proposal" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(
      slug: "ship-auth",
      title: "Ship auth",
      body: "Group the auth work.",
      kind: "epic",
      repository: repository
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm"
    }.not_to change(Epic, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
    expect(proposal.reload).to be_proposed
  end

  it "rejects proposed child proposals when rejecting an Epic proposal" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(
      slug: "ship-auth",
      title: "Ship auth",
      body: "Group the auth work.",
      kind: "epic",
      repository: repository
    )
    proposed_child = proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-schema",
      title: "Auth schema",
      body: "Add tables.",
      repository: repository
    )
    confirmed_child = proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-ui",
      title: "Auth UI",
      body: "Add screens.",
      repository: repository,
      state: "confirmed"
    )
    withdrawn_child = proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-cleanup",
      title: "Auth cleanup",
      body: "Remove dead code.",
      repository: repository,
      state: "withdrawn"
    )

    post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/reject"

    expect(response).to have_http_status(:ok)
    expect(proposal.reload).to be_rejected
    expect(proposed_child.reload).to be_rejected
    expect(proposed_child.rejected_at).to be_present
    expect(confirmed_child.reload).to be_confirmed
    expect(confirmed_child.rejected_at).to be_nil
    expect(withdrawn_child.reload).to be_withdrawn
    expect(withdrawn_child.rejected_at).to be_nil
  end

  it "rejects product-owner confirmation of Job proposals targeting an Epic" do
    user.update!(role: "product_owner")
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    epic = Factories.epic(user: user, repository: repository, state: "backlog")
    proposal = chat.proposals.create!(
      slug: "auth-map",
      title: "Map auth",
      body: "Map it.",
      repository: repository,
      target_epic: epic
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm"
    }.not_to change(Job, :count)

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.fetch("error")).to include("code" => "forbidden", "message" => be_present)
    expect(proposal.reload).to be_proposed
  end

  it "allows product-owner confirmation of a brand-new Epic bundle with its required child Job" do
    user.update!(role: "product_owner")
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(
      slug: "ship-auth",
      title: "Ship auth",
      body: "Group the auth work.",
      kind: "epic",
      repository: repository
    )
    proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-schema",
      title: "Auth schema",
      body: "Add tables.",
      repository: repository
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm"
    }.to change(Job, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(proposal.reload).to be_confirmed
    expect(proposal.epic).to be_present
  end

  it "rejects product-owner confirmation of Epic bundles that add child Jobs to an existing Epic" do
    user.update!(role: "product_owner")
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    epic = Factories.epic(user: user, repository: repository, state: "backlog")
    proposal = chat.proposals.create!(
      slug: "ship-auth",
      title: "Ship auth",
      body: "Group the auth work.",
      kind: "epic",
      repository: repository,
      target_epic: epic
    )
    proposal.child_proposals.create!(
      chat_session: chat,
      slug: "auth-schema",
      title: "Auth schema",
      body: "Add tables.",
      repository: repository
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/confirm"
    }.not_to change(Job, :count)

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.fetch("error")).to include("code" => "forbidden", "message" => be_present)
    expect(proposal.reload).to be_proposed
  end

  it "defers proposal outcome notice when an agent turn is active" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(slug: "cleanup", title: "Clean up", body: "Sweep it.")
    SpawnedProcess.create!(
      kind: "agent",
      command: "claude --print",
      workdir: chat.workspace_root.to_s,
      hostname: "worker-1",
      started_at: Time.current,
      pid: 1234
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/reject"
    }.to change { chat.messages.reload.where(role: "system").count }.by(1)
      .and change { chat.messages.reload.where(role: "user").count }.by(0)
      .and change(ChatQueuedMessage, :count).by(1)

    expect(ChatTurnJob).not_to have_been_enqueued

    expect(response).to have_http_status(:ok)
    control_event = chat.messages.where(role: "system").order(:created_at, :id).last
    expected_outcome_content = {
      "text" => %(Proposal rejected. "Clean up" was discarded.),
      "source" => "proposal_notification",
      "acknowledgment" => "Rejected proposal cleanup."
    }
    expect(control_event.content).to include(expected_outcome_content)

    queued = chat.chat_queued_messages.pending.order(:created_at, :id).last
    expect(queued).to be_present
    expect(queued.content).to include(expected_outcome_content)
    expect(queued.content["_role"]).to eq("system")
    expect(chat.reload.queued_messages_payload).to eq([])
  end

  it "batches deferred proposal outcome notices into one follow-up turn after the active turn completes" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    first = chat.proposals.create!(slug: "auth-map", title: "Map auth", body: "Map it.")
    second = chat.proposals.create!(slug: "cleanup", title: "Clean up", body: "Sweep it.")
    chat.messages.create!(role: "assistant", proposal: first, content: { "text" => "Proposal proposed." })
    chat.messages.create!(role: "assistant", proposal: second, content: { "text" => "Another proposal." })
    process = SpawnedProcess.create!(
      kind: "agent",
      command: "claude --print",
      workdir: chat.workspace_root.to_s,
      hostname: "worker-1",
      started_at: Time.current,
      pid: 1234
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{first.id}/confirm"
      expect(response).to have_http_status(:ok)
      post "/api/v1/app/chats/#{chat.id}/proposals/#{second.id}/confirm"
      expect(response).to have_http_status(:ok)
    }.to change(Job, :count).by(2)
      .and change(ChatQueuedMessage, :count).by(2)

    expect(ChatTurnJob).not_to have_been_enqueued
    process.update!(finished_at: Time.current, outcome: "succeeded")

    expect {
      expect(ChatQueuedMessagePromoter.deliver_one_if_idle!(chat)).to be true
    }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer)).once

    batch_message = chat.messages.where(role: "system").order(:created_at, :id).last
    expect(batch_message.content["source"]).to eq("queued_internal_notice_batch")
    expect(batch_message.content["notices"].size).to eq(2)
    expect(batch_message.content["notices"]).to contain_exactly(
      a_hash_including(
        "text" => %(Proposal confirmed. #{first.reload.job.slug} "Map auth" was created.),
        "source" => "proposal_notification",
        "outcome" => "confirmed",
        "acknowledgment" => "Confirmed #{first.job.slug}."
      ),
      a_hash_including(
        "text" => %(Proposal confirmed. #{second.reload.job.slug} "Clean up" was created.),
        "source" => "proposal_notification",
        "outcome" => "confirmed",
        "acknowledgment" => "Confirmed #{second.job.slug}."
      )
    )
    expect(chat.chat_queued_messages.pending).to be_empty
  end

  it "enqueues a proposal outcome ChatTurnJob immediately when no agent turn is active" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    proposal = chat.proposals.create!(slug: "cleanup", title: "Clean up", body: "Sweep it.")

    expect {
      post "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}/reject"
    }.to change { chat.messages.reload.where(role: "system").count }.by(1)
      .and have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

    expect(ChatQueuedMessage.count).to eq(0)
    expect(response).to have_http_status(:ok)
    control_event = chat.messages.where(role: "system").order(:created_at, :id).last
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, control_event.id)
  end

  it "confirms and rejects pending actions through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job_to_cancel = Factories.job_record(repository: repository)
    job_to_keep = Factories.job_record(repository: repository, issue_number: 43)
    confirm_action = chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => job_to_cancel.id })
    reject_action = chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => job_to_keep.id })

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to contain_exactly(
      include("id" => confirm_action.id, "label" => "Cancel #{job_to_cancel.slug}", "app_confirm_path" => "/api/v1/app/chats/#{chat.id}/pending_actions/#{confirm_action.id}/confirm"),
      include("id" => reject_action.id, "label" => "Cancel #{job_to_keep.slug}", "app_cancel_path" => "/api/v1/app/chats/#{chat.id}/pending_actions/#{reject_action.id}")
    )

    post "/api/v1/app/chats/#{chat.id}/pending_actions/#{confirm_action.id}/confirm"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action queued.")
    expect(confirm_action.reload).to be_confirming
    expect(confirm_action.execution_step).to eq("Waiting for background worker...")

    perform_enqueued_jobs(only: ChatPendingActionConfirmationJob)

    expect(confirm_action.reload).to be_confirmed
    expect(job_to_cancel.reload).to be_closed

    delete "/api/v1/app/chats/#{chat.id}/pending_actions/#{reject_action.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action rejected.")
    expect(reject_action.reload).to be_rejected
    expect(job_to_keep.reload).to be_open
  end

  it "renders a pending action group as a single card and confirms every member, reporting partial failure" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    succeeding_job = Factories.job_record(repository: repository, state: "closed")
    failing_job = Factories.job_record(repository: repository, issue_number: 43, state: "closed")
    allow_any_instance_of(Job).to receive(:reopen!).and_wrap_original do |original, *args|
      raise ArgumentError, "Reopen failed" if original.receiver == failing_job

      original.call(*args)
    end
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: [
        { action: "reopen_job", payload: { "job_id" => succeeding_job.id } },
        { action: "reopen_job", payload: { "job_id" => failing_job.id } }
      ]
    )
    member_ids = group.chat_pending_actions.pluck(:id)

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to be_empty
    expect(parse_body["pending_action_groups"]).to contain_exactly(
      include(
        "id" => group.id,
        "label" => "Reopen job (2)",
        "state" => "pending",
        "app_confirm_path" => "/api/v1/app/chats/#{chat.id}/pending_action_groups/#{group.id}/confirm",
        "app_reject_path" => "/api/v1/app/chats/#{chat.id}/pending_action_groups/#{group.id}/reject",
        "app_dismiss_path" => "/api/v1/app/chats/#{chat.id}/pending_action_groups/#{group.id}",
        "members" => contain_exactly(
          include("id" => member_ids.first, "label" => "Reopen #{succeeding_job.slug}", "state" => "pending"),
          include("id" => member_ids.second, "label" => "Reopen #{failing_job.slug}", "state" => "pending")
        )
      )
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/pending_action_groups/#{group.id}/confirm"
    }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer)).once

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to start_with("Batch result: 1 applied, 0 skipped/ineligible, 1 failed.\nFailed:")
    expect(group.reload).to be_confirmed
    expect(succeeding_job.reload).to be_open
    expect(failing_job.reload.state).to eq("closed")

    expect(parse_body["pending_action_groups"]).to be_empty
    outcome = chat.messages.where(role: "system").order(:created_at, :id).last
    expect(outcome.content).to include("source" => "pending_action_group_notification", "outcome" => "confirmed")
    expect(outcome.content.fetch("text")).to include("Batch result: 1 applied, 0 skipped/ineligible, 1 failed.", "Failed: Reopen #{failing_job.slug}", "Reopen failed")

    get "/api/v1/app/chats/#{chat.id}"
    expect(parse_body["pending_action_groups"]).to be_empty
  end

  it "rejects every member of a pending action group through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job_one = Factories.job_record(repository: repository, state: "closed")
    job_two = Factories.job_record(repository: repository, issue_number: 43, state: "closed")
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: [
        { action: "reopen_job", payload: { "job_id" => job_one.id } },
        { action: "reopen_job", payload: { "job_id" => job_two.id } }
      ]
    )

    post "/api/v1/app/chats/#{chat.id}/pending_action_groups/#{group.id}/reject"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Rejected 2 pending actions.")
    expect(group.reload).to be_rejected
    expect(job_one.reload).to be_closed
    expect(job_two.reload).to be_closed
    expect(parse_body["pending_action_groups"]).to be_empty
  end

  it "lets the operator dismiss a resolved pending action group through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job_one = Factories.job_record(repository: repository, state: "closed")
    job_two = Factories.job_record(repository: repository, issue_number: 43, state: "closed")
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: [
        { action: "reopen_job", payload: { "job_id" => job_one.id } },
        { action: "reopen_job", payload: { "job_id" => job_two.id } }
      ]
    )
    group.confirm_all!(user: user)

    delete "/api/v1/app/chats/#{chat.id}/pending_action_groups/#{group.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action group dismissed.")
    expect(group.reload).to be_confirmed
    expect(group.dismissed_at).to be_present
    expect(parse_body["pending_action_groups"]).to be_empty

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_action_groups"]).to be_empty
  end

  it "does not dismiss an unresolved pending action group through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository, state: "closed")
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: [ { action: "reopen_job", payload: { "job_id" => job.id } } ]
    )

    delete "/api/v1/app/chats/#{chat.id}/pending_action_groups/#{group.id}"

    expect(response).to have_http_status(:unprocessable_content)
    expect(group.reload).to be_pending
  end

  it "422s when confirming or rejecting an already-resolved pending action group" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository, state: "closed")
    group = PendingActionGroup.create_with_members!(
      chat_session: chat,
      member_attributes: [ { action: "reopen_job", payload: { "job_id" => job.id } } ]
    )
    group.reject_all!

    post "/api/v1/app/chats/#{chat.id}/pending_action_groups/#{group.id}/confirm"
    expect(response).to have_http_status(:unprocessable_content)

    post "/api/v1/app/chats/#{chat.id}/pending_action_groups/#{group.id}/reject"
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "lets the operator cancel feedback still queued behind the job's current run" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository)
    action = chat.pending_actions.create!(
      action: "submit_chat_feedback", state: "queued",
      payload: { "job_id" => job.id, "feedback" => "Proceed without the cluster drills." }, requested_by: "agent"
    )

    delete "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action cancelled.")
    expect(action.reload).to be_cancelled
  end

  it "lets the operator dismiss a confirmation whose worker stopped without recording an outcome" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository)
    action = chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => job.id })
    action.update!(state: "confirming", execution_status: "running", execution_step: "Starting CI repair rerun...")
    # Stalled: nothing has touched it since well before the grace period, so
    # the card would otherwise keep a spinner with no way to clear it --
    # `confirming` is neither rejectable nor terminal.
    action.update_columns(updated_at: (ChatPendingAction::CONFIRMATION_STALL_GRACE + 1.minute).ago)

    delete "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action hidden.")
    expect(action.reload.dismissed_at).to be_present
    expect(action).to be_failed
    expect(action.execution_error).to include("ConfirmationStalled")
  end

  it "drops a failed pending action card on its own after it has been visible for a while" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository)
    action = chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => job.id })
    action.update!(state: "confirming")
    action.fail_confirmation!(StandardError.new("boom"))

    get "/api/v1/app/chats/#{chat.id}"
    expect(parse_body["pending_actions"].map { |item| item["id"] }).to eq([ action.id ])

    travel ChatPendingAction::FAILED_CARD_VISIBLE_FOR + 1.minute do
      get "/api/v1/app/chats/#{chat.id}"
      expect(parse_body["pending_actions"]).to be_empty
    end
    expect(action.reload).to be_failed
  end

  it "lets the operator dismiss a failed pending action through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository)
    action = chat.pending_actions.create!(
      action: "cancel_job",
      payload: { "job_id" => job.id }
    )
    action.update!(state: "confirming")
    action.fail_confirmation!(StandardError.new("boom"))

    get "/api/v1/app/chats/#{chat.id}"

    # The card's X renders only with this path; the slim terminal payload
    # once dropped it, leaving failed cards with no way to close.
    expect(parse_body["pending_actions"]).to contain_exactly(include(
      "id" => action.id,
      "state" => "failed",
      "app_cancel_path" => "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}"
    ))
    expect(action.reload.outcome_message).to be_present
    clear_enqueued_jobs

    expect {
      get "/api/v1/app/chats/#{chat.id}"
    }.not_to have_enqueued_job(ChatTurnJob)
    expect(action.reload.outcome_message).to be_present

    expect {
      delete "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}"
    }.not_to have_enqueued_job(ChatTurnJob)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action hidden.")
    expect(parse_body["pending_action_outcome"]).to include(
      "id" => action.id,
      "action" => "cancel_job",
      "state" => "failed",
      "execution_status" => "failed",
      "execution_error" => "StandardError: boom"
    )
    expect(action.reload).to be_failed
    expect(action.dismissed_at).to be_present
    expect(action.execution_error).to eq("StandardError: boom")

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to be_empty
  end

  it "retires a failed authorization request dismissed through the app API from every payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    request = chat.pending_actions.create!(
      request_kind: "authorization_request", action: "coworker_tool_call", requested_by: "agent",
      origin: chat, subject: user, payload: { "tool_name" => "execute_query", "arguments" => {} }
    )
    request.authorization_items.create!(
      kind: "operation", capability: "database.read", capability_version: 1,
      operation: "database.read/query", operation_version: 1, resource_type: "none",
      invocation_fingerprint: "sha256:failed", normalized_arguments: {},
      effects: [], policy_chain: [], decisive_rule: {}, requested_durations: [ "invocation" ]
    )
    request.update_columns(state: "failed")
    anchor = chat.messages.create!(role: "assistant", content: { "text" => "needs permission" }, pending_action: request)
    clear_enqueued_jobs

    expect {
      delete "/api/v1/app/chats/#{chat.id}/pending_actions/#{request.id}"
      expect(response).to have_http_status(:ok)
      delete "/api/v1/app/chats/#{chat.id}/pending_actions/#{request.id}"
      expect(response).to have_http_status(:ok)
    }.not_to have_enqueued_job(ChatTurnJob)

    request.reload
    expect(request).to be_dismissed
    expect(request.dismissed_at).to be_present
    expect(chat.messages.where(role: "system").count).to eq(0)

    get "/api/v1/app/chats/#{chat.id}"
    expect(parse_body["pending_actions"]).to be_empty
    message = parse_body.fetch("messages").find { |m| m["id"] == anchor.id }
    expect(message["pending_action"]).to be_nil
    expect(message["pending_action_retired"]).to be(true)
    expect(message["pending_action_retirement_hides_message"]).to be(false)
    expect(message["text"]).to eq("needs permission")
  end

  it "retires terminal pending actions after their durable outcome exists, including after reload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    completed_action = chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => Factories.job_record(repository: repository).id })
    action_without_outcome = chat.pending_actions.create!(action: "retry_job", payload: { "job_id" => Factories.job_record(repository: repository, issue_number: 44).id })
    completed_action.update!(state: "confirmed", confirmed_at: Time.current)
    action_without_outcome.update_columns(state: "confirmed", confirmed_at: 1.minute.ago, updated_at: Time.current)

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"].map { |action| action.fetch("id") }).to contain_exactly(action_without_outcome.id)

    get "/api/v1/app/chats/#{chat.id}"
    expect(parse_body["pending_actions"].map { |action| action.fetch("id") }).to contain_exactly(action_without_outcome.id)
  end

  it "includes coworker tool review details in the pending-action card payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    sql = "SELECT * FROM audit_events WHERE detail = '#{"diagnostic " * 40}'"
    action = chat.pending_actions.create!(
      action: "coworker_tool_call",
      requested_by: "agent",
      payload: {
        "tool_name" => "execute_query",
        "arguments" => { "sql" => sql, "api_token" => "secret-token-value" },
        "actor" => { "name" => "Gilfoyle", "handle" => "gilfoyle", "avatar_key" => "comet" }
      }
    )

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to contain_exactly(
      include(
        "id" => action.id,
        "action" => "coworker_tool_call",
        "review" => {
          "tool_name" => "execute_query",
          "arguments" => { "sql" => sql, "api_token" => "secret-token-value" },
          "actor" => { "name" => "Gilfoyle", "handle" => "gilfoyle", "avatar_key" => "comet" }
        }
      )
    )
  end

  it "does not confirm a coworker authorization request with unresolved items" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    request = chat.pending_actions.create!(
      request_kind: "authorization_request",
      action: "coworker_tool_call",
      requested_by: "agent",
      origin: chat,
      subject: user,
      payload: { "tool_name" => "execute_query", "arguments" => { "sql" => "SELECT 1" } }
    )
    request.authorization_items.create!(
      kind: "operation", capability: "database.read", capability_version: 1,
      operation: "database.read/query", operation_version: 1, resource_type: "none",
      invocation_fingerprint: "sha256:pending", normalized_arguments: { "sql" => "SELECT 1" },
      effects: [], policy_chain: [], decisive_rule: {}, requested_durations: [ "invocation" ]
    )

    post "/api/v1/app/chats/#{chat.id}/pending_actions/#{request.id}/confirm"

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
    expect(request.reload).to be_pending
  end

  it "serializes humanized authorization item presentation without relying on raw keys in the card" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    request = chat.pending_actions.create!(
      request_kind: "authorization_request", action: "coworker_tool_call", requested_by: "agent",
      origin: chat, subject: user, payload: { "tool_name" => "send_chat_message", "arguments" => {} }
    )
    request.authorization_items.create!(
      kind: "operation", capability: "syrus.communication@v1", capability_version: 1,
      operation: "syrus.communication/send_chat_message@v1", operation_version: 1, resource_type: "none",
      invocation_fingerprint: "sha256:presentation", normalized_arguments: {},
      effects: [ "communication" ], policy_chain: [], decisive_rule: {}, requested_durations: [ "invocation" ]
    )

    get "/api/v1/app/chats/#{chat.id}"

    action = parse_body.fetch("pending_actions").first
    expect(action.fetch("authorization_presentation")).to include("statement" => "Send a message to another chat", "consequences" => [ "send a message" ])
    item = action.fetch("authorization_items").first
    expect(item.fetch("presentation")).to include("statement" => "Send a message to another chat", "consequences" => [ "send a message" ])
  end

  it "records a coworker operation denial without creating legacy possession" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    coworker = Coworkers::Coworker.create!(
      owner_user: user, name: "Maya", handle: "maya-auth", workspace_repo: repository.remote_url
    )
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    request = chat.pending_actions.create!(
      request_kind: "authorization_request", action: "coworker_tool_call",
      requested_by: "agent", origin: chat, subject: coworker, runtime_role: AgentRole::COWORKER_CHAT,
      payload: { "tool_name" => "read_syrus_logs", "arguments" => { "query" => "errors" } }
    )
    operation = request.authorization_items.create!(
      kind: "operation", capability: "ops.read_logs", capability_version: 1,
      operation: "ops.read_logs/read_syrus_logs", operation_version: 1, resource_type: "none",
      invocation_fingerprint: "sha256:pending", normalized_arguments: { "query" => "errors" },
      effects: [], policy_chain: [], decisive_rule: {}, requested_durations: [ "invocation" ]
    )
    post "/api/v1/app/chats/#{chat.id}/pending_actions/#{request.id}/authorization_items/#{operation.id}/decision",
      params: { decision: "denied" }

    expect(response).to have_http_status(:ok)
    expect(operation.reload).to be_denied
    expect(coworker.grants).to be_empty
    expect(request.reload).to be_rejected
  end

  it "retires a confirmed repository-document action to a slim card and keeps its document" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    action = chat.pending_actions.create!(
      action: "create_repo_document",
      requested_by: "agent",
      payload: { "repository_id" => repository.id, "title" => "Runbook", "body" => "# Ship safely" }
    )

    expect(action.confirm!).to be(true)
    document = action.reload.result
    # Completed cards are retired once their durable outcome message exists;
    # clear it to exercise the card payload for a confirmed action that is
    # still visible.
    action.update_columns(outcome_message_id: nil)
    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to contain_exactly(
      {
          "id" => action.id, "label" => %(Create document "Runbook"), "state" => "confirmed",
          "app_cancel_path" => "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}"
        }
    )
    expect(document).to have_attributes(title: "Runbook", content_type: "text/markdown", attachable: repository)
  end

  it "includes title, submitted description, and repository resource for unanchored submit_coding_changes pending actions" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    action = chat.pending_actions.create!(
      action: "submit_coding_changes",
      requested_by: "agent",
      payload: {
        "repository_id" => repository.id,
        "branch" => "syrus/chat-42-handoff-7",
        "title" => "Add dark mode toggle",
        "description" => "Implemented a dark mode toggle in the settings panel."
      }
    )

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to contain_exactly(
      include(
        "id" => action.id,
        "label" => "Add dark mode toggle",
        "resource_title" => "acme/widgets",
        "resource_url" => "/repositories/#{repository.id}"
      )
    )
    detail = parse_body["pending_actions"].first["detail"]
    expect(detail).to eq("Implemented a dark mode toggle in the settings panel.")
    expect(detail).not_to include("**Branch:**")
    expect(detail).not_to include("coding_handoff")
  end

  # Regression: an action anchored to its tool call was dropped from
  # `pending_actions` to avoid a duplicate card, but the composer carousel fed
  # by that list is the only place with Confirm/Reject -- the tool card on the
  # message is read-only -- so the operator had no way to confirm it.
  it "keeps an anchored pending action in the composer list while it awaits a decision" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository)
    action = chat.pending_actions.create!(action: "cancel_job", requested_by: "agent", payload: { "job_id" => job.id })
    message = chat.messages.create!(
      role: "tool_use",
      tool_name: "cancel_job",
      pending_action: action,
      content: { "text" => "Cancel it?" }
    )
    action.update!(chat_message_id: message.id)

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body.fetch("pending_actions").map { |item| item.fetch("id") }).to eq([ action.id ])
    anchored = parse_body.fetch("messages").find { |item| item.fetch("id") == message.id }
    expect(anchored.fetch("pending_action")).to include("id" => action.id, "state" => "pending")
  end

  it "serializes a settled anchored pending action only with its message" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository)
    action = chat.pending_actions.create!(action: "cancel_job", requested_by: "agent", payload: { "job_id" => job.id })
    message = chat.messages.create!(
      role: "tool_use",
      tool_name: "cancel_job",
      pending_action: action,
      content: { "text" => "Cancel it?" }
    )
    action.update!(chat_message_id: message.id)
    action.update_columns(state: "rejected")

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body.fetch("pending_actions")).to be_empty
    anchored = parse_body.fetch("messages").find { |item| item.fetch("id") == message.id }
    expect(anchored.fetch("pending_action")).to include("id" => action.id, "state" => "rejected")
  end

  it "labels an unanchored reconcile_job_state repair action and links its target Job instead of rendering a blank card" do
    admin = Factories.user(admin: true)
    admin_repository = Factories.repository(user: admin, owner: "acme", name: "ops")
    job = Factories.job_record(user: admin, repository: admin_repository, pr_number: 42)
    Workflow.create!(job:, trigger_kind: "initial", state: "succeeded")
    chat = ChatSession.create!(user: admin, title: "Ops", pinned: true, last_message_at: Time.current)
    action = chat.pending_actions.create!(
      action: "reconcile_job_state",
      reason: "Job is stuck ready with a merged PR.",
      payload: { "job_id" => job.id, "mode" => "mark_implemented_from_ready_pr" }
    )

    sign_in_as(admin)
    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to contain_exactly(
      include(
        "id" => action.id,
        "label" => "Reconcile state for JOB-#{job.id} (mark_implemented_from_ready_pr)",
        "detail" => "Mode: mark_implemented_from_ready_pr",
        "reason" => "Job is stuck ready with a merged PR.",
        "resource_title" => job.issue_title,
        "resource_url" => "/jobs/#{job.id}"
      )
    )
  end

  it "does not serialize pending-action metadata for an origin-restricted Job" do
    user.update!(global_role: "user")
    job = Factories.job_record(
      user: user,
      repository: repository,
      issue_title: "Private background task",
      origin: "private_tasks",
      origin_id: "7"
    )
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    action = chat.pending_actions.create!(
      action: "cancel_job",
      requested_by: "agent",
      payload: { "job_id" => job.id }
    )

    sign_in_as(user)
    with_job_visibility_restriction(origin: "private_tasks", visible_origin_ids: []) do
      get "/api/v1/app/chats/#{chat.id}"

      serialized = parse_body.fetch("pending_actions").find { |pending| pending.fetch("id") == action.id }
      expect(serialized).not_to have_key("resource_title")
      expect(serialized).not_to have_key("resource_url")
      expect(response.body).not_to include(job.issue_title)
    end
  end

  it "links the target Epic for unanchored archive_epic pending actions" do
    sign_in_as(user)
    epic = Factories.epic(user: user, repository: repository, title: "Careful archive target")
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    action = chat.pending_actions.create!(
      action: "archive_epic",
      requested_by: "agent",
      payload: { "epic_id" => epic.id }
    )

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to contain_exactly(
      include(
        "id" => action.id,
        "label" => "Archive Epic ##{epic.id}",
        "resource_title" => "Careful archive target",
        "resource_url" => "/epics/#{epic.id}"
      )
    )
  end

  it "confirms admin retry_job pending actions for user-owned Jobs through the app API" do
    admin = Factories.user(admin: true, claude_oauth_token: "oat-admin")
    admin_repository = Factories.repository(user: admin, owner: "acme", name: "supervised")
    chat = ChatSession.create!(user: admin, title: "Ops", pinned: true, last_message_at: Time.current)
    job = Job.create!(
      user: admin,
      repository: admin_repository,
      kind: "direct",
      issue_number: nil,
      issue_title: "Manual job",
      issue_body: "Do the thing."
    )
    Workflows::Initial.instantiate(job: job).update!(state: "succeeded")
    action = chat.pending_actions.create!(
      action: "retry_job",
      payload: { "job_id" => job.id }
    )

    sign_in_as(admin)

    expect {
      post "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}/confirm"
    }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(action.id)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action queued.")
    expect(action.reload).to be_confirming

    perform_enqueued_jobs(only: ChatPendingActionConfirmationJob)

    expect(action.reload).to be_confirmed
    expect(job.workflows.where(trigger_kind: "retry").count).to eq(1)
    expect(RunJob).to have_been_enqueued
  end

  it "returns not found when confirming admin retry_job pending actions for inaccessible Jobs" do
    admin = Factories.user(admin: true, claude_oauth_token: "oat-admin")
    other_user = Factories.user
    other_repository = Factories.repository(user: other_user, owner: "acme", name: "other")
    other_job = Factories.job_record(user: other_user, repository: other_repository)
    chat = ChatSession.create!(user: admin, title: "Ops", pinned: true, last_message_at: Time.current)
    action = chat.pending_actions.create!(
      action: "retry_job",
      payload: { "job_id" => other_job.id }
    )

    sign_in_as(admin)

    expect {
      post "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}/confirm"
    }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(action.id)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action queued.")

    perform_enqueued_jobs(only: ChatPendingActionConfirmationJob)

    expect(action.reload).to be_failed
    expect(action.execution_error).to include("ActiveRecord::RecordNotFound")
    expect(RunJob).not_to have_been_enqueued
  end

  it "returns not found when confirming admin retry_job pending actions for missing Jobs" do
    admin = Factories.user(admin: true, claude_oauth_token: "oat-admin")
    chat = ChatSession.create!(user: admin, title: "Ops", pinned: true, last_message_at: Time.current)
    action = chat.pending_actions.create!(
      action: "retry_job",
      payload: { "job_id" => Job.maximum(:id).to_i + 1000 }
    )

    sign_in_as(admin)

    expect {
      post "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}/confirm"
    }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(action.id)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action queued.")

    perform_enqueued_jobs(only: ChatPendingActionConfirmationJob)

    expect(action.reload).to be_failed
    expect(action.execution_error).to include("ActiveRecord::RecordNotFound")
    expect(RunJob).not_to have_been_enqueued
  end

  it "confirms chat feedback pending actions through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository, state: "implemented")
    action = chat.pending_actions.create!(
      action: "submit_chat_feedback",
      payload: { "job_id" => job.id, "feedback" => "Please tighten this implementation." }
    )
    message = chat.messages.create!(role: "assistant", content: { "text" => "Feedback queued." }, pending_action: action)

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to contain_exactly(
      include("id" => action.id, "label" => "Submit feedback on #{job.slug}", "detail" => "Please tighten this implementation.", "chat_message_id" => message.id)
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}/confirm"
    }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(action.id)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action queued.")
    expect(action.reload).to be_confirming

    perform_enqueued_jobs(only: ChatPendingActionConfirmationJob)

    workflow = action.reload.result

    expect(action).to be_confirmed
    expect(workflow).to have_attributes(trigger_kind: "chat_feedback")
    expect(workflow.artifact("chat_feedback")).to eq("Please tighten this implementation.")
  end

  it "confirms check_job_mergeability pending actions through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository, pr_number: 42)
    action = chat.pending_actions.create!(
      action: "check_job_mergeability",
      payload: { "job_id" => job.id }
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}/confirm"
    }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(action.id)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action queued.")
    expect(action.reload).to be_confirming

    perform_enqueued_jobs(only: ChatPendingActionConfirmationJob)

    expect(action.reload).to be_confirmed
    expect(PollRebaseJob).to have_been_enqueued.with(job.id, bypass_cache: true)
  end

  it "returns a validation error when confirming check_job_mergeability for a job without a PR" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository)
    action = chat.pending_actions.create!(
      action: "check_job_mergeability",
      payload: { "job_id" => job.id }
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}/confirm"
    }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(action.id)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action queued.")

    perform_enqueued_jobs(only: ChatPendingActionConfirmationJob)

    expect(action.reload).to be_failed
    expect(action.execution_error).to include("No PR on this Job to check.")
    expect(PollRebaseJob).not_to have_been_enqueued
  end

  it "returns a validation error when confirming check_job_mergeability for an inaccessible job" do
    user.update!(global_role: "user")
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    other_user = Factories.user
    other_repository = Factories.repository(user: other_user, owner: "acme", name: "other")
    other_job = Factories.job_record(user: other_user, repository: other_repository, pr_number: 42)
    action = chat.pending_actions.create!(
      action: "check_job_mergeability",
      payload: { "job_id" => other_job.id }
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}/confirm"
    }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(action.id)

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action queued.")

    perform_enqueued_jobs(only: ChatPendingActionConfirmationJob)

    expect(action.reload).to be_failed
    expect(action.execution_error).to include("Job is not accessible.")
    expect(PollRebaseJob).not_to have_been_enqueued
  end

  it "does not confirm pending actions from another chat through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    other_chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository, pr_number: 42)
    action = other_chat.pending_actions.create!(
      action: "check_job_mergeability",
      payload: { "job_id" => job.id }
    )

    expect {
      post "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}/confirm"
    }.not_to have_enqueued_job(PollRebaseJob)

    expect(response).to have_http_status(:not_found)
    expect(action.reload).to be_pending
  end

  it "repairs and emits tool-call anchors for check_job_mergeability pending actions" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository)
    action = chat.pending_actions.create!(
      action: "check_job_mergeability",
      payload: { "job_id" => job.id }
    )
    tool_use = chat.messages.create!(
      role: "tool_use",
      tool_name: "syrus-chat-sidecar.check_job_mergeability",
      tool_use_id: "toolu_mergeability",
      content: {
        "type" => "tool_use",
        "id" => "toolu_mergeability",
        "name" => "check_job_mergeability",
        "input" => { "job_id" => job.id }
      }
    )
    chat.messages.create!(
      role: "tool_result",
      tool_name: "syrus-chat-sidecar.check_job_mergeability",
      tool_use_id: "toolu_mergeability",
      content: {
        "type" => "tool_result",
        "tool_use_id" => "toolu_mergeability",
        "content" => [
          {
            "type" => "text",
            "text" => JSON.generate(
              pending_action_id: action.id,
              state: "pending",
              message: "Check mergeability for #{job.slug}?"
            )
          }
        ],
        "is_error" => false
      }
    )

    get "/api/v1/app/chats/#{chat.id}"

    # Still awaiting confirmation, so it stays in the composer carousel too.
    expect(parse_body["pending_actions"].map { |item| item["id"] }).to eq([ action.id ])
    anchored = parse_body["messages"].find { |message| message["id"] == tool_use.id }
    expect(anchored["pending_action"]).to include(
      "id" => action.id,
      "label" => "Check mergeability for #{job.slug}"
    )
    expect(action.reload).to have_attributes(tool_call_message: tool_use, tool_use_id: "toolu_mergeability")
  end

  it "does not scan old tool results forever for stale unanchored pending actions" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository)
    action = chat.pending_actions.create!(
      action: "check_job_mergeability",
      payload: { "job_id" => job.id },
      created_at: 2.days.ago,
      updated_at: 2.days.ago
    )
    tool_use = chat.messages.create!(
      role: "tool_use",
      tool_name: "syrus-chat-sidecar.check_job_mergeability",
      tool_use_id: "toolu_old_mergeability",
      content: {
        "type" => "tool_use",
        "id" => "toolu_old_mergeability",
        "name" => "check_job_mergeability",
        "input" => { "job_id" => job.id }
      }
    )
    chat.messages.create!(
      role: "tool_result",
      tool_name: "syrus-chat-sidecar.check_job_mergeability",
      tool_use_id: "toolu_old_mergeability",
      content: {
        "type" => "tool_result",
        "tool_use_id" => "toolu_old_mergeability",
        "content" => [
          {
            "type" => "text",
            "text" => JSON.generate(
              pending_action_id: action.id,
              state: "pending",
              message: "Check mergeability for #{job.slug}?"
            )
          }
        ],
        "is_error" => false
      }
    )

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(action.reload.tool_call_message).to be_nil
    expect(parse_body["pending_actions"]).to contain_exactly(
      include(
        "id" => action.id,
        "label" => "Check mergeability for #{job.slug}",
        "chat_message_id" => nil
      )
    )
    expect(tool_use.reload.pending_action_id).to be_nil
  end

  it "counts proposed chat proposals and pending actions in the chat header payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    chat.proposals.create!(slug: "map-auth", title: "Map auth", body: "Map it.")
    chat.proposals.create!(slug: "confirmed-auth", title: "Confirmed auth", body: "Done.", state: "confirmed")
    chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => Factories.job_record(repository: repository).id })
    chat.pending_actions.create!(action: "retry_job", state: "queued", payload: { "job_id" => Factories.job_record(repository: repository, issue_number: 44).id })

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body.dig("chat", "pending_proposal_count")).to eq(2)
  end

  it "returns a pure pending proposal count in the chat detail payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    chat.proposals.create!(slug: "map-auth", title: "Map auth", body: "Map it.")
    chat.proposals.create!(slug: "confirmed-auth", title: "Confirmed auth", body: "Done.", state: "confirmed")
    chat.pending_actions.create!(action: "cancel_job", payload: { "job_id" => Factories.job_record(repository: repository).id })

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_proposal_count"]).to eq(1)
  end

  it "renders queued pending actions and lets the operator cancel them" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    job = Factories.job_record(repository: repository, state: "running")
    action = chat.pending_actions.create!(
      action: "submit_chat_feedback",
      state: "queued",
      payload: { "job_id" => job.id, "feedback" => "Please tighten this implementation." }
    )

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to contain_exactly(
      include("id" => action.id, "state" => "queued", "label" => "Submit feedback on #{job.slug}", "detail" => "Please tighten this implementation.")
    )

    delete "/api/v1/app/chats/#{chat.id}/pending_actions/#{action.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Pending action cancelled.")
    expect(action.reload).to be_cancelled
  end

  it "renders schedule recurring pending action details through the app API" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)
    action = chat.pending_actions.create!(
      user: user,
      repository: repository,
      action_type: "schedule_recurring",
      payload: {
        "label" => "Nightly sweep",
        "cron_expression" => "15 2 * * *",
        "prompt" => "Review open issues and suggest cleanup."
      }
    )

    get "/api/v1/app/chats/#{chat.id}"

    expect(parse_body["pending_actions"]).to contain_exactly(
      include(
        "id" => action.id,
        "label" => "Nightly sweep",
        "detail" => "Nightly sweep — 15 2 * * *\n\nReview open issues and suggest cleanup."
      )
    )
  end

  it "appends a message through the app API and returns the refreshed payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.day.ago)

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Now inspect proposals" } }
    }.to change { chat.messages.count }.by(1)
      .and have_enqueued_job(ChatTitleJob).with(chat.id, kind_of(Integer))
      .and have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

    expect(response).to have_http_status(:ok)
    expect(chat.reload.last_message_at).to be > 1.minute.ago
    expect(parse_body["message"]).to eq("Message sent.")
    expect(parse_body).not_to include("turn_in_flight", "agent_busy")
    expect(parse_body.dig("chat", "turn_in_flight")).to eq(true)
    expect(parse_body.dig("chat", "agent_busy")).to eq(false)
  end

  it "does not overwrite a title generated while the message endpoint is handling a stale chat instance" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.day.ago)
    title_written = false
    allow_any_instance_of(ChatSession).to receive(:should_trigger_agent?).and_wrap_original do |method, *args|
      unless title_written
        title_written = true
        ChatSession.where(id: method.receiver.id).update_all(title: "Generated title", title_auto_fallback: false)
      end
      method.call(*args)
    end

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Now inspect proposals" } }
    }.to have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

    expect(response).to have_http_status(:ok)
    expect(chat.reload).to have_attributes(
      title: "Generated title",
      title_auto_fallback: false
    )
    expect(ChatTitleJob).not_to have_been_enqueued
  end

  it "pins the selected provider when sending the first message to an empty chat" do
    sign_in_as(user)
    user.update!(codex_api_key: "sk-test", chat_provider: "claude")
    chat = ChatSession.create!(user: user, repository: repository, chat_provider: "claude")

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: { chat_provider: "codex", chat_message: { text: "Start with Codex" } }
    }.to change { chat.messages.count }.by(1)
      .and have_enqueued_job(ChatTurnJob).with(chat.id, kind_of(Integer))

    expect(response).to have_http_status(:ok)
    expect(chat.reload.chat_provider).to eq("codex")
    expect(chat.effective_chat_provider).to eq("codex")
  end

  it "ignores chat_provider on the message endpoint after a chat has started" do
    sign_in_as(user)
    user.update!(codex_api_key: "sk-test", chat_provider: "claude")
    chat = ChatSession.create!(user: user, repository: repository, chat_provider: "claude", last_message_at: 1.day.ago)
    chat.messages.create!(role: "user", content: { "text" => "Original provider" }, sender_user_id: user.id)

    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_provider: "codex", chat_message: { text: "Stay pinned" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.chat_provider).to eq("claude")
  end

  it "enqueues title generation from a goal command sent to an unnamed chat" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.day.ago)

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "/goal plan launch" } }
    }.to change(ChatGoal, :count).by(1)
      .and have_enqueued_job(ChatTitleJob).with(chat.id, nil, { message_text: "plan launch" })

    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq("Goal updated.")
    expect(chat.reload.messages.where(role: "user")).to be_empty
  end

  it "stores valid file attachments on a chat message" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.day.ago)
    attachment = chat.chat_file_attachments.create!(name: "aqueduct.png", mime_type: "image/png", byte_size: 11, checksum: "checksum")

    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Inspect this image", attachments: [ { id: attachment.id } ] } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.messages.last.content).to eq(
      "text" => "Inspect this image",
      "attachments" => [
        {
          "id" => attachment.id,
          "name" => "aqueduct.png",
          "mime_type" => "image/png",
          "size" => 11
        }
      ]
    )
  end

  it "rejects inline attachment data on the write path" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.day.ago)

    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Inspect", attachments: [ { name: "notes.txt", mime_type: "text/plain", data: "MQ==" } ] } }

    expect(response).to have_http_status(:unprocessable_content)
  end

  it "rejects an attachment uploaded by another user" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.day.ago)
    other_chat = ChatSession.create!(user: Factories.user)
    attachment = other_chat.chat_file_attachments.create!(name: "secret.txt", mime_type: "text/plain", byte_size: 1, checksum: "checksum")
    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Inspect", attachments: [ { id: attachment.id } ] } }

    expect(response).to have_http_status(:unprocessable_content)
  end

  it "keeps ordinary chat message content unchanged when attachments are omitted" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.day.ago)

    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Now inspect proposals" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.messages.last.content).to eq("text" => "Now inspect proposals")
  end

  it "streams a chat turn as server-sent events for CLI clients" do
    user.update!(api_token: "cli-token")
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.day.ago)
    allow(ChatTurnJob).to receive(:perform_later) do |chat_id, _message_id|
      ChatSession.find(chat_id).messages.create!(role: "assistant", content: { text: "Built **aqueducts**." })
    end

    post "/api/v1/app/chats/#{chat.id}/message",
         params: { content: "Now inspect proposals" },
         headers: {
           "Authorization" => "Bearer cli-token",
           "Accept" => "text/event-stream"
         }

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/event-stream")
    expect(response.body).to include("event: message")
    expect(response.body).not_to include("event: text_chunk")
    expect(response.body).to include("Built **aqueducts**.")
    expect(response.body).to include("event: turn_complete")
    expect(chat.reload.messages.where(role: "user").last.content).to eq("text" => "Now inspect proposals")
  end

  it "streams turn_complete immediately for an unmentioned group-chat message, without waiting on an agent turn" do
    user.update!(api_token: "cli-token")
    chat = ChatSession.create!(user: user, repository: repository, conversation_kind: "group", last_message_at: 1.day.ago)
    chat.chat_participants.create!(user: Factories.user, role: "member")

    post "/api/v1/app/chats/#{chat.id}/message",
         params: { content: "Hello everyone" },
         headers: {
           "Authorization" => "Bearer cli-token",
           "Accept" => "text/event-stream"
         }

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/event-stream")
    expect(ChatTurnJob).not_to have_been_enqueued
    events = response.body.scan(/^data: (.+)$/)
    expect(events).not_to be_empty
    events.each do |(json)|
      expect(JSON.parse(json).fetch("v")).to eq(ApiVersion::CURRENT)
    end
    expect(response.body).to include("event: turn_complete")
    expect(response.body).not_to include("event: text_chunk")
  end

  it "uses the first user message for a delayed initial title" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.day.ago)
    first = chat.messages.create!(role: "user", content: { "text" => "Build the calendar" }, created_at: 1.hour.ago)

    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Also add email alerts" } }

    expect(response).to have_http_status(:ok)
    expect(ChatTitleJob).to have_been_enqueued.with(chat.id, first.id)
  end

  it "uses the first active user message for a delayed title after history is cleared" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: 1.day.ago)
    chat.messages.create!(
      role: "user",
      content: { "text" => "Discarded title seed" },
      created_at: 1.hour.ago,
      deleted_at: Time.current,
      deleted_by_user: user
    )

    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "Current title seed" } }

    expect(response).to have_http_status(:ok)
    active_message = chat.active_messages.where(role: "user").sole
    expect(ChatTitleJob).to have_been_enqueued.with(chat.id, active_message.id)
  end

  it "retries title generation on the next message when the stored title is a failed-generation fallback" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: repository.name, title_auto_fallback: true, last_message_at: 1.day.ago)
    first = chat.messages.create!(role: "user", content: { "text" => "Build the calendar" }, created_at: 1.hour.ago)

    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "continue" } }

    expect(response).to have_http_status(:ok)
    expect(ChatTitleJob).to have_been_enqueued.with(chat.id, first.id)
  end

  it "does not re-trigger title generation on the next message once a real title is stored" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, title: "Calendar planning", last_message_at: 1.day.ago)
    chat.messages.create!(role: "user", content: { "text" => "Build the calendar" }, created_at: 1.hour.ago)

    post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "continue" } }

    expect(response).to have_http_status(:ok)
    expect(ChatTitleJob).not_to have_been_enqueued
  end

  it "returns a validation error for blank chat messages" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository, last_message_at: Time.current)

    expect {
      post "/api/v1/app/chats/#{chat.id}/message", params: { chat_message: { text: "  " } }
    }.not_to change(ChatMessage, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.message_blank"))
  end

  it "does not attach another user's repository" do
    sign_in_as(user)
    foreign = Factories.repository(user: Factories.user)

    expect {
      post "/api/v1/app/chats", params: { repository_id: foreign.id }
    }.not_to change(ChatSession, :count)

    expect(response).to have_http_status(:not_found)
  end

  describe "PATCH /api/v1/app/chats/:id repository_id" do
    it "changes the repository attachment before the first message" do
      sign_in_as(user)
      replacement = Factories.repository(user: user, owner: "acme", name: "replacement")
      chat = ChatSession.create!(user: user, repository: repository)

      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { repository_id: replacement.id } }

      expect(response).to have_http_status(:ok)
      expect(parse_body["message"]).to eq("Chat repository updated.")
      expect(parse_body.dig("chat", "id")).to eq(chat.id)
      expect(chat.reload.attached_repositories).to contain_exactly(replacement)
    end

    it "clears the repository attachment before the first message" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)

      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { repository_id: "" } }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("chat", "repository")).to be_nil
      expect(chat.reload.attached_repositories).to be_empty
    end

    it "does not change the repository after the first message" do
      sign_in_as(user)
      replacement = Factories.repository(user: user, owner: "acme", name: "replacement")
      chat = ChatSession.create!(user: user, repository: repository)
      chat.messages.create!(role: "user", content: { "text" => "Start" }, sender_user_id: user.id)

      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { repository_id: replacement.id } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.repository_change_too_late"))
      expect(chat.reload.repository).to eq(repository)
    end
  end

  describe "POST /api/v1/app/chats/:id/switch_provider" do
    let(:chat) { ChatSession.create!(user: user) }

    it "returns 401 when not signed in" do
      post "/api/v1/app/chats/#{chat.id}/switch_provider", params: { provider: "codex" }

      expect(response).to have_http_status(:unauthorized)
    end

    it "enqueues SwitchChatProviderJob with the target provider" do
      sign_in_as(user)
      user.update!(codex_api_key: "sk-test")

      expect {
        post "/api/v1/app/chats/#{chat.id}/switch_provider", params: { provider: "codex" }
      }.to have_enqueued_job(SwitchChatProviderJob).with(chat.id, "codex")

      expect(response).to have_http_status(:ok)
      expect(parse_body["message"]).to eq("Switching to codex.")
      expect(chat.reload.chat_provider).to eq("claude")
    end

    it "returns 422 for an invalid provider" do
      sign_in_as(user)

      post "/api/v1/app/chats/#{chat.id}/switch_provider", params: { provider: "unknown" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
    end

    it "returns 422 for an unconfigured provider" do
      sign_in_as(user)

      post "/api/v1/app/chats/#{chat.id}/switch_provider", params: { provider: "codex" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.fetch("error")).to include("code" => "validation_failed", "message" => be_present)
    end

    it "returns 422 when a turn is in-flight" do
      sign_in_as(user)
      user.update!(codex_api_key: "sk-test")
      chat.messages.create!(role: "user", content: { "text" => "hello" })

      expect {
        post "/api/v1/app/chats/#{chat.id}/switch_provider", params: { provider: "codex" }
      }.not_to have_enqueued_job(SwitchChatProviderJob)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("turn_in_flight")
    end
  end

  describe "POST /api/v1/app/chats/:id/daemon_connection" do
    let(:chat) { ChatSession.create!(user: user, mode: "local") }

    def enable_local_mode
      Feature.find_or_initialize_by(slug: "local_mode")
             .update!(category: "Labs", name: "Local Mode", enabled: true)
    end

    it "returns 401 when not signed in" do
      post "/api/v1/app/chats/#{chat.id}/daemon_connection", params: { state: "connected" }

      expect(response).to have_http_status(:unauthorized)
    end

    it "returns 403 when local mode is not enabled" do
      sign_in_as(user)
      Feature.find_or_initialize_by(slug: "local_mode")
             .update!(category: "Labs", name: "Local Mode", enabled: false)

      post "/api/v1/app/chats/#{chat.id}/daemon_connection", params: { state: "connected" }

      expect(response).to have_http_status(:forbidden)
      expect(parse_body.dig("error", "code")).to eq("forbidden")
    end

    it "returns 422 when chat is not in local mode" do
      sign_in_as(user)
      enable_local_mode
      other_chat = ChatSession.create!(user: user, mode: "planning")

      post "/api/v1/app/chats/#{other_chat.id}/daemon_connection", params: { state: "connected" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
    end

    it "returns 422 for an invalid state" do
      sign_in_as(user)
      enable_local_mode

      post "/api/v1/app/chats/#{chat.id}/daemon_connection", params: { state: "flying" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
    end

    it "records connected state with repo and branch" do
      sign_in_as(user)
      enable_local_mode

      post "/api/v1/app/chats/#{chat.id}/daemon_connection",
           params: { state: "connected", repo: "acme/widgets", branch: "main" }

      expect(response).to have_http_status(:ok)
      chat.reload
      expect(chat.local_daemon_state).to eq("connected")
      expect(chat.local_daemon_repo).to eq("acme/widgets")
      expect(chat.local_daemon_branch).to eq("main")
    end

    it "records disconnected state and clears repo and branch" do
      sign_in_as(user)
      enable_local_mode
      chat.update!(local_daemon_state: "connected", local_daemon_repo: "acme/widgets", local_daemon_branch: "main")

      post "/api/v1/app/chats/#{chat.id}/daemon_connection", params: { state: "disconnected" }

      expect(response).to have_http_status(:ok)
      chat.reload
      expect(chat.local_daemon_state).to eq("disconnected")
      expect(chat.local_daemon_repo).to be_nil
      expect(chat.local_daemon_branch).to be_nil
    end
  end

  it "exposes available chat models through bootstrap instead of each chat payload" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)

    get "/api/v1/app/bootstrap"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.dig("chat_capabilities", "available_chat_models", "claude")).to include(
      include("value" => "claude-opus-4-7", "label" => "Claude Opus 4.7"),
      include("value" => "claude-sonnet-4-6", "label" => "Claude Sonnet 4.6"),
      include("value" => "claude-haiku-4-5-20251001", "label" => "Claude Haiku 4.5")
    )
    get "/api/v1/app/chats/#{chat.id}"
    expect(parse_body.dig("chat", "chat_model")).to be_nil
    expect(parse_body.dig("chat", "available_chat_models")).to be_nil
  end

  it "returns empty available_chat_models when the effective provider is not claude" do
    sign_in_as(user)
    user.update!(codex_api_key: "sk-test")
    chat = ChatSession.create!(user: user, repository: repository, chat_provider: "codex")

    get "/api/v1/app/chats/#{chat.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("chat", "available_chat_models")).to be_nil
  end

  it "updates chat_model to a valid Claude model and returns it in the payload", :app_events do
    sign_in_as(user)
    allow(AppUserChannel).to receive(:broadcast_to).and_call_original
    chat = ChatSession.create!(user: user, repository: repository)
    chat.messages.create!(role: "user", content: { "text" => "Do not reload me." })

    queries = capture_sql do
      patch "/api/v1/app/chats/#{chat.id}", params: { chat: { chat_model: "claude-sonnet-4-6" } }
    end

    expect(response).to have_http_status(:ok)
    expect(chat.reload.chat_model).to eq("claude-sonnet-4-6")
    expect(parse_body.dig("chat", "chat_model")).to eq("claude-sonnet-4-6")
    expect(parse_body["message"]).to eq("Chat model updated.")
    expect(parse_body).not_to have_key("messages")
    expect(queries.grep(/FROM ["`]?chat_messages["`]?/i)).to be_empty
    expect(AppUserChannel).to have_received(:broadcast_to).with(user, hash_including(
      "type" => "updated",
      "resource" => "chat",
      "id" => chat.id,
      "changed" => [ "header" ],
      "payload" => hash_including(
        "action" => "update_header",
        "chat" => hash_including("chat_model" => "claude-sonnet-4-6")
      )
    )).at_least(:once)

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { chat_model: "" } }

    expect(response).to have_http_status(:ok)
    expect(chat.reload.chat_model).to be_nil
    expect(parse_body.dig("chat", "chat_model")).to be_nil
  end

  it "rejects an invalid chat_model value for a claude session" do
    sign_in_as(user)
    chat = ChatSession.create!(user: user, repository: repository)

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { chat_model: "gpt-4o" } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "message")).to eq(I18n.t("api.chats.errors.invalid_model"))
    expect(chat.reload.chat_model).to be_nil
  end

  it "rejects a chat_model when the session's effective provider has no supported models" do
    sign_in_as(user)
    user.update!(codex_api_key: "sk-test")
    chat = ChatSession.create!(user: user, repository: repository, chat_provider: "codex")

    patch "/api/v1/app/chats/#{chat.id}", params: { chat: { chat_model: "claude-sonnet-4-6" } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(chat.reload.chat_model).to be_nil
  end

  describe "participant-based access" do
    let(:owner) { Factories.user(claude_oauth_token: "oat-owner") }
    let(:participant) { Factories.user(claude_oauth_token: "oat-participant") }
    let(:stranger) { Factories.user }
    let(:owner_repository) { Factories.repository(user: owner) }
    let(:owner_chat) { ChatSession.create!(user: owner, repository: owner_repository, title: "Multi-party planning") }

    before { owner_chat.chat_participants.create!(user: participant, role: "member") }

    it "lets a participant (non-owner) read the chat via show" do
      sign_in_as(participant)

      get "/api/v1/app/chats/#{owner_chat.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("chat", "id")).to eq(owner_chat.id)
    end

    it "lets a participant post a message" do
      sign_in_as(participant)

      post "/api/v1/app/chats/#{owner_chat.id}/message", params: { content: "What is the plan?" }

      expect(response).to have_http_status(:ok)
      message = owner_chat.messages.where(role: "user").last
      expect(message.sender_user_id).to eq(participant.id)
    end

    it "does not let a participant answer a delegated agent question" do
      response_chat = ChatSession.create!(user: owner, repository: owner_repository)
      question = owner_chat.agent_questions.create!(
        questions: [ { "question" => "Continue?", "options" => [ "yes", "no" ], "multiple" => false } ],
        asked_at: Time.current,
        response_chat_session: response_chat
      )
      sign_in_as(participant)

      expect {
        post "/api/v1/app/chats/#{owner_chat.id}/agent_questions/#{question.id}/answer", params: { answers: [ "yes" ] }
      }.not_to have_enqueued_job(ChatTurnJob)

      expect(response).to have_http_status(:forbidden)
      expect(question.reload.answers).to be_nil
      expect(response_chat.messages).to be_empty
    end

    it "does not let a chat-share recipient answer a delegated agent question" do
      owner_chat.chat_shares.create!(target: stranger, shared_by_user: owner)
      response_chat = ChatSession.create!(user: owner, repository: owner_repository)
      question = owner_chat.agent_questions.create!(
        questions: [ { "question" => "Continue?", "options" => [ "yes", "no" ], "multiple" => false } ],
        asked_at: Time.current,
        response_chat_session: response_chat
      )
      sign_in_as(stranger)

      expect {
        post "/api/v1/app/chats/#{owner_chat.id}/agent_questions/#{question.id}/answer", params: { answers: [ "yes" ] }
      }.not_to have_enqueued_job(ChatTurnJob)

      expect(response).to have_http_status(:forbidden)
      expect(question.reload.answers).to be_nil
      expect(response_chat.messages).to be_empty
    end

    it "does not let a participant reject the owner's pending action" do
      action = owner_chat.pending_actions.create!(action: "pause_landing_queue", payload: {})
      sign_in_as(participant)

      delete "/api/v1/app/chats/#{owner_chat.id}/pending_actions/#{action.id}"

      expect(response).to have_http_status(:not_found)
      expect(action.reload).to be_pending
    end

    it "does not let a participant confirm the owner's pending action" do
      action = owner_chat.pending_actions.create!(action: "pause_landing_queue", payload: {})
      sign_in_as(participant)

      expect {
        post "/api/v1/app/chats/#{owner_chat.id}/pending_actions/#{action.id}/confirm"
      }.not_to have_enqueued_job(ChatPendingActionConfirmationJob)

      expect(response).to have_http_status(:not_found)
      expect(action.reload).to be_pending
    end

    it "does not let a chat-share recipient confirm the owner's pending action" do
      owner_chat.chat_shares.create!(target: stranger, shared_by_user: owner)
      action = owner_chat.pending_actions.create!(action: "pause_landing_queue", payload: {})
      sign_in_as(stranger)

      expect {
        post "/api/v1/app/chats/#{owner_chat.id}/pending_actions/#{action.id}/confirm"
      }.not_to have_enqueued_job(ChatPendingActionConfirmationJob)

      expect(response).to have_http_status(:forbidden)
      expect(action.reload).to be_pending
    end

    it "does not let a participant reject the owner's pending action group" do
      job = Factories.job_record(repository: owner_repository, state: "closed")
      group = PendingActionGroup.create_with_members!(
        chat_session: owner_chat,
        member_attributes: [ { action: "reopen_job", payload: { "job_id" => job.id } } ]
      )
      sign_in_as(participant)

      post "/api/v1/app/chats/#{owner_chat.id}/pending_action_groups/#{group.id}/reject"

      expect(response).to have_http_status(:not_found)
      expect(group.reload).to be_pending
      expect(group.chat_pending_actions.first).to be_pending
    end

    it "returns 404 for a user who is not a participant" do
      sign_in_as(stranger)

      get "/api/v1/app/chats/#{owner_chat.id}"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "sender_user_id tracking" do
    let(:chat) { ChatSession.create!(user: user, title: "Tracking test") }

    it "records sender_user_id on user messages posted via the message action" do
      sign_in_as(user)

      post "/api/v1/app/chats/#{chat.id}/message", params: { content: "Hello" }

      expect(response).to have_http_status(:ok)
      message = chat.messages.where(role: "user").last
      expect(message.sender_user_id).to eq(user.id)
    end

    it "records sender_user_id on user messages when creating a chat with an initial message" do
      sign_in_as(user)

      post "/api/v1/app/chats", params: { content: "Create and send" }

      expect(response).to have_http_status(:created)
      new_chat = ChatSession.find(parse_body.dig("chat", "id"))
      message = new_chat.messages.where(role: "user").last
      expect(message.sender_user_id).to eq(user.id)
    end
  end

  def create_indexed_message(chat_session, text:, role: "assistant")
    message = chat_session.messages.create!(role: role, content: { "text" => text })
    ChatMessageSearchIndex.insert(message)
    message
  end

  # A legacy row: an attachment carrying its bytes inline in the message
  # content. Nothing writes these any more -- moving attachments into storage
  # added a validation against embedded data -- but the rows are still in the
  # database, so the paths that read them still need covering. Written the way
  # they exist, which means past the validation that now forbids them.
  def create_legacy_inline_attachment_message(chat_session, text:, attachments:)
    message = chat_session.messages.build(role: "user", content: { "text" => text, "attachments" => attachments })
    message.save!(validate: false)
    message
  end

  def create_stored_attachment(chat_session, name:, mime_type:, bytes:)
    attachment = chat_session.chat_file_attachments.build(name: name, mime_type: mime_type, byte_size: bytes.bytesize, checksum: "pending")
    attachment.file.attach(io: StringIO.new(bytes), filename: name, content_type: mime_type)
    attachment.save!
    attachment
  end

  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      queries << payload[:sql] unless payload[:name].to_s.match?(/\ASCHEMA|TRANSACTION\z/)
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  describe "GET /api/v1/app/chats/:id/messages" do
    # The stream collapses a run of consecutive tool calls into one card, so a
    # window counted in messages can serve a surface the reader cannot scroll.
    # These cover the wiring: that the endpoint and the initial payload both
    # reach past such a run.
    it "serves a window that reaches past a collapsed run of tool calls" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      chat.messages.create!(role: "user", content: { "text" => "where did the run fail?" })
      40.times do
        chat.messages.create!(role: "tool_use", tool_name: "read_run_transcript", content: { "text" => "call" })
        chat.messages.create!(role: "tool_result", tool_name: "read_run_transcript", content: { "text" => "ok" })
      end
      chat.messages.create!(role: "assistant", content: { "text" => "here is what I found" })

      get "/api/v1/app/chats/#{chat.id}/messages"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("messages").size).to eq(82)
      expect(parse_body.fetch("has_more_older")).to be(false)
    end

    it "pages older messages before a cursor" do
      sign_in_as(user)
      chat = ChatSession.create!(user: user, repository: repository)
      oldest = chat.messages.create!(role: "user", content: { "text" => "oldest" })
      newest = chat.messages.create!(role: "assistant", content: { "text" => "newest" })

      get "/api/v1/app/chats/#{chat.id}/messages", params: { before: newest.id }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("messages").map { |message| message.fetch("id") }).to eq([ oldest.id ])
      expect(parse_body.fetch("has_more_older")).to be(false)
    end
  end

  def prepare_search_tables
    SearchRecord.connection.execute("DROP TABLE IF EXISTS chat_message_fts")
    SearchRecord.connection.execute("DROP TABLE IF EXISTS chat_search_metadata")
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE chat_message_fts
      USING fts5(
        content,
        user_id UNINDEXED,
        chat_session_id UNINDEXED,
        chat_message_id UNINDEXED,
        role UNINDEXED,
        created_at UNINDEXED,
        tokenize = 'porter unicode61'
      )
    SQL
    SearchRecord.connection.execute(<<~SQL)
      CREATE TABLE chat_search_metadata (
        key TEXT PRIMARY KEY,
        value TEXT
      )
    SQL
  end
end
