require "rails_helper"

RSpec.describe "App API unified search", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  before do
    allow(AppEvents).to receive(:broadcast)
    prepare_search_tables
    sign_in_as(user)
  end

  def parse_body
    JSON.parse(response.body)
  end

  def results
    parse_body.fetch("results")
  end

  def filter_q(tree)
    Filters::QueryParam.encode(tree)
  end

  it "returns 400 when the query is blank or too short" do
    get "/api/v1/app/search", params: { query: " a " }

    expect(response).to have_http_status(:bad_request)
    expect(parse_body.first).to eq([ "v", ApiVersion::CURRENT ])
    expect(parse_body.dig("error", "code")).to eq("bad_request")
  end

  it "rejects unknown result types" do
    get "/api/v1/app/search", params: { query: "deploy", types: [ "job", "unknown_result_type" ] }

    expect(response).to have_http_status(:bad_request)
    expect(parse_body.dig("error", "code")).to eq("bad_request")
  end

  it "names every supported result type in the unknown-type diagnostic" do
    get "/api/v1/app/search", params: { query: "deploy", controls: "only" }
    supported = parse_body.fetch("controls").fetch("types").pluck("type")
    expect(supported).to include("job", "epic", "chat")

    get "/api/v1/app/search", params: { query: "deploy", types: [ "unknown_result_type" ] }

    message = parse_body.fetch("error").fetch("message")
    supported.each { |type| expect(message).to match(/\b#{Regexp.escape(type)}\b/) }
  end

  it "merges jobs, epics, and chat messages into normalized ranked results" do
    weaker_job = Factories.job_record(
      user: user,
      repository: repository,
      issue_title: "Weaker job",
      issue_body: "deploy transcript"
    )
    stronger_job = Factories.job_record(
      user: user,
      repository: repository,
      issue_title: "Stronger job",
      issue_body: "deploy deploy deploy transcript",
      state: "running"
    )
    epic = Factories.epic(user: user, repository: repository, title: "Launch epic", state: "in_progress")
    chat_session = ChatSession.create!(user: user, repository: repository, title: "Launch chat")
    chat_message = ChatMessage.create!(chat_session: chat_session, role: "assistant", content: { "text" => "deploy transcript" })

    epic.update!(description: "deploy planning")
    GlobalSearch::JobIndex.upsert(weaker_job)
    GlobalSearch::JobIndex.upsert(stronger_job)
    GlobalSearch::EpicIndex.upsert(epic)
    ChatMessageSearchIndex.insert(chat_message)

    get "/api/v1/app/search", params: { query: "deploy" }

    expect(response).to have_http_status(:ok)
    expect(parse_body.keys.first).to eq("v")
    expect(parse_body.fetch("v")).to eq(ApiVersion::CURRENT)
    by_type_and_id = results.index_by { |row| [ row.fetch("type"), row.fetch("id") ] }
    expect(results.map { |row| row["type"] }).to contain_exactly("job", "job", "epic", "chat")
    expect(parse_body).not_to have_key("controls")
    expect(by_type_and_id.fetch([ "job", stronger_job.id ])).to include(
      "type" => "job",
      "id" => stronger_job.id,
      "slug" => stronger_job.slug,
      "title" => "Stronger job",
      "rank" => 0.0,
      "path" => job_path(stronger_job),
      "state" => "running",
      "repository_slug" => "acme/widgets",
      "created_at" => stronger_job.created_at.iso8601
    )
    expect(by_type_and_id.fetch([ "job", stronger_job.id ]).fetch("snippet")).to include("<mark>deploy</mark>")
    expect(by_type_and_id.fetch([ "job", stronger_job.id ]).fetch("rank"))
      .to be < by_type_and_id.fetch([ "job", weaker_job.id ]).fetch("rank")
    expect(by_type_and_id.fetch([ "epic", epic.id ])).to include(
      "type" => "epic",
      "id" => epic.id,
      "slug" => epic.slug,
      "title" => "Launch epic",
      "path" => epic_path(epic),
      "state" => "in_progress",
      "repository_slug" => "acme/widgets"
    )
    expect(by_type_and_id.fetch([ "chat", chat_message.id ])).to include(
      "type" => "chat",
      "id" => chat_message.id,
      "title" => "Launch chat",
      "path" => chat_path(chat_session, message_id: chat_message.id),
      "state" => nil,
      "repository_slug" => "acme/widgets"
    )
    expect(results.map { |row| row.fetch("rank") }).to all(be_between(0.0, 1.0).inclusive)
  end

  it "limits searches to requested types" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Deploy job")
    epic = Factories.epic(user: user, repository: repository, title: "Deploy epic")
    chat_session = ChatSession.create!(user: user, repository: repository, title: "Deploy chat")
    chat_message = ChatMessage.create!(chat_session: chat_session, role: "user", content: { "text" => "deploy chat" })
    GlobalSearch::JobIndex.upsert(job)
    GlobalSearch::EpicIndex.upsert(epic)
    ChatMessageSearchIndex.insert(chat_message)

    get "/api/v1/app/search", params: { query: "deploy", types: [ "job" ], limit: 500 }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "job", "id" => job.id))
  end

  it "returns controls without running result queries when only controls are requested" do
    provider = Class.new do
      def self.search_type = "controls_test"
      def self.filter_subject = :job
      def self.row_id_key = :job_id
      def self.search_rows(query:, user:, limit:) = raise("controls-only requests must not search")
      def self.result_json(row:, user:) = raise("controls-only requests must not serialize")
    end
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "controls_only_search_plugin", version: "1.0.0", provides: { "global_search:source" => provider })

    get "/api/v1/app/search", params: { query: "deploy", types: [ "controls_test" ], controls: "only" }

    expect(response).to have_http_status(:ok)
    expect(results).to be_empty
    expect(parse_body.dig("controls", "filter_schema").map { |field| field.fetch("field") }).to include("repository_id", "created_at", "updated_at")
  end

  it "searches bare uppercase FTS5 operator words as text instead of returning a server error" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Deploy NOT rollback")
    GlobalSearch::JobIndex.upsert(job)

    get "/api/v1/app/search", params: { query: "deploy NOT", types: [ "job" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "job", "id" => job.id))
  end

  # The query is tokenized and quoted into a valid FTS5 expression before it
  # reaches MATCH, so text that is FTS5 syntax never produces a parse error.
  ['deploy AND', '(deploy', 'deploy:', 'NEAR('].each do |hostile|
    it "answers 200 for the FTS5-syntax query #{hostile.inspect} instead of a parse error" do
      job = Factories.job_record(user: user, repository: repository, issue_title: "Deploy job")
      GlobalSearch::JobIndex.upsert(job)

      get "/api/v1/app/search", params: { query: hostile, types: [ "job" ] }

      expect(response).to have_http_status(:ok)
    end
  end

  it "falls back to legacy plain-text q when query is absent" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Legacy deploy job")
    GlobalSearch::JobIndex.upsert(job)

    get "/api/v1/app/search", params: { q: "deploy" }

    expect(response).to have_http_status(:ok)
    expect(results).to include(include("type" => "job", "id" => job.id))
    expect(parse_body.fetch("filter")).to be_nil
  end

  it "returns an existing job when searching by JOB slug" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Unindexed slug target")

    get "/api/v1/app/search", params: { query: job.slug }

    expect(response).to have_http_status(:ok)
    expect(results).to include(
      include(
        "type" => "job",
        "id" => job.id,
        "slug" => job.slug,
        "title" => "Unindexed slug target",
        "snippet" => "<mark>#{job.slug}</mark>",
        "path" => job_path(job),
        "repository_slug" => "acme/widgets"
      )
    )
  end

  it "ranks an exact JOB slug match ahead of indexed text that mentions the slug" do
    target = Factories.job_record(user: user, repository: repository, issue_number: 5, issue_title: "Exact slug target")
    mention = Factories.job_record(user: user, repository: repository, issue_title: "Mention-heavy competing job")
    target.update!(issue_body: "This target mentions #{target.slug} once.")
    mention.update!(issue_body: ([ target.slug ] * 20).join(" "))
    GlobalSearch::JobIndex.upsert(target)
    GlobalSearch::JobIndex.upsert(mention)

    get "/api/v1/app/search", params: { query: target.slug, types: [ "job" ] }

    expect(response).to have_http_status(:ok)
    expect(results.map { |row| row.fetch("id") }).to start_with(target.id, mention.id)
    expect(results.first).to include(
      "type" => "job",
      "id" => target.id,
      "slug" => target.slug,
      "snippet" => "<mark>#{target.slug}</mark>"
    )
  end

  it "returns an existing epic when searching by EPIC slug" do
    epic = Factories.epic(user: user, repository: repository, title: "Unindexed epic target")

    get "/api/v1/app/search", params: { query: epic.slug }

    expect(response).to have_http_status(:ok)
    expect(results).to include(
      include(
        "type" => "epic",
        "id" => epic.id,
        "slug" => epic.slug,
        "title" => "Unindexed epic target",
        "snippet" => "<mark>#{epic.slug}</mark>",
        "path" => epic_path(epic),
        "repository_slug" => "acme/widgets"
      )
    )
  end

  it "returns accessible repositories for exact full-slug and name matches without an index" do
    repository
    same_name = Factories.repository(user: user, owner: "other", name: "widgets")

    get "/api/v1/app/search", params: { query: "ACME/WIDGETS", types: [ "repository" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(
      include(
        "type" => "repository",
        "id" => repository.id,
        "title" => "acme/widgets",
        "snippet" => "<mark>acme/widgets</mark>",
        "path" => repository_path(repository),
        "state" => "active",
        "repository_slug" => nil
      )
    )

    get "/api/v1/app/search", params: { query: "WiDgEtS", types: [ "repository" ] }

    expect(response).to have_http_status(:ok)
    expect(results.map { |row| row.fetch("id") }).to contain_exactly(repository.id, same_name.id)
  end

  it "does not return partial or inaccessible repository matches" do
    other_user = Factories.user
    hidden_repository = Factories.repository(user: other_user, owner: "private", name: "widgets")

    get "/api/v1/app/search", params: { query: "widget", types: [ "repository" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to be_empty

    get "/api/v1/app/search", params: { query: hidden_repository.slug, types: [ "repository" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to be_empty
  end

  it "ranks an exact EPIC slug match ahead of indexed text that mentions the slug" do
    target = Factories.epic(user: user, repository: repository, title: "Exact epic target")
    mention = Factories.epic(user: user, repository: repository, title: "Mention-heavy competing epic")
    target.update!(description: "This target mentions #{target.slug} once.")
    mention.update!(description: ([ target.slug ] * 20).join(" "))
    GlobalSearch::EpicIndex.upsert(target)
    GlobalSearch::EpicIndex.upsert(mention)

    get "/api/v1/app/search", params: { query: target.slug, types: [ "epic" ] }

    expect(response).to have_http_status(:ok)
    expect(results.map { |row| row.fetch("id") }).to start_with(target.id, mention.id)
    expect(results.first).to include(
      "type" => "epic",
      "id" => target.id,
      "slug" => target.slug,
      "snippet" => "<mark>#{target.slug}</mark>"
    )
  end

  it "returns indexed jobs and epics from a repository shared with the current user" do
    owner = Factories.user
    shared_repository = Factories.repository(user: owner, owner: "shared", name: "widgets")
    shared_repository.repository_memberships.create!(user: user, role: "read")
    job = Factories.job_record(user: owner, repository: shared_repository, issue_title: "Shared needle job", state: "running")
    epic = Factories.epic(user: owner, repository: shared_repository, title: "Shared needle epic", state: "in_progress")
    GlobalSearch::JobIndex.upsert(job)
    GlobalSearch::EpicIndex.upsert(epic)

    tree = { "and" => [ { "field" => "state", "op" => "is", "value" => "running" } ] }
    get "/api/v1/app/search", params: { query: "needle", q: filter_q(tree), types: [ "job" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "job", "id" => job.id, "repository_slug" => "shared/widgets"))

    get "/api/v1/app/search", params: { query: "needle", types: [ "epic" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "epic", "id" => epic.id, "repository_slug" => "shared/widgets"))
  end

  it "returns exact job and epic slugs from a repository shared with the current user" do
    owner = Factories.user
    shared_repository = Factories.repository(user: owner, owner: "shared", name: "slugs")
    shared_repository.repository_memberships.create!(user: user, role: "read")
    job = Factories.job_record(user: owner, repository: shared_repository, issue_title: "Shared slug job")
    epic = Factories.epic(user: owner, repository: shared_repository, title: "Shared slug epic")

    get "/api/v1/app/search", params: { query: job.slug, types: [ "job" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "job", "id" => job.id, "slug" => job.slug))

    get "/api/v1/app/search", params: { query: epic.slug, types: [ "epic" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "epic", "id" => epic.id, "slug" => epic.slug))
  end

  it "returns an accessible chat for its exact slug without exposing it to non-participants" do
    owner = Factories.user
    participant = Factories.user
    stranger = Factories.user
    chat_session = ChatSession.create!(user: owner, title: "Shared slug chat")
    chat_session.chat_participants.create!(user: participant, role: "member")
    message = ChatMessage.create!(
      chat_session: chat_session,
      role: "user",
      content: { "text" => "Transcript text that does not contain the canonical reference" }
    )

    sign_in_as(participant)
    get "/api/v1/app/search", params: { query: "chat-#{chat_session.id}", types: [ "chat" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(
      include(
        "type" => "chat",
        "id" => message.id,
        "title" => "Shared slug chat",
        "path" => chat_path(chat_session, message_id: message.id)
      )
    )

    sign_in_as(stranger)
    get "/api/v1/app/search", params: { query: "CHAT-#{chat_session.id}", types: [ "chat" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to be_empty
  end

  it "groups chat message matches by chat session" do
    chat_session = ChatSession.create!(user: user, repository: repository, title: "Launch chat")
    best_message = ChatMessage.create!(chat_session: chat_session, role: "assistant", content: { "text" => "deploy deploy deploy transcript" }, created_at: 5.minutes.ago)
    grouped_messages = 4.times.map do |index|
      ChatMessage.create!(chat_session: chat_session, role: "user", content: { "text" => "deploy follow-up #{index}" }, created_at: index.minutes.ago)
    end
    other_chat = ChatSession.create!(user: user, repository: repository, title: "Other chat")
    other_message = ChatMessage.create!(chat_session: other_chat, role: "assistant", content: { "text" => "deploy elsewhere" })
    ([ best_message, other_message ] + grouped_messages).each { |message| ChatMessageSearchIndex.insert(message) }

    get "/api/v1/app/search", params: { query: "deploy", types: [ "chat" ] }

    expect(response).to have_http_status(:ok)
    expect(results.length).to eq(2)
    launch_result = results.find { |result| result["title"] == "Launch chat" }
    expect(launch_result).to include(
      "type" => "chat",
      "id" => best_message.id,
      "path" => chat_path(chat_session, message_id: best_message.id),
      "total_match_count" => 5,
      "has_more_matches" => true
    )
    expect(launch_result.fetch("grouped_matches").length).to eq(3)
    expect(launch_result.fetch("grouped_matches").map { |match| match.fetch("id") }).to match_array(grouped_messages.map(&:id).first(3))
    expect(results.find { |result| result["title"] == "Other chat" }).to include("total_match_count" => 1, "has_more_matches" => false)
  end

  it "returns chat matches to participants without exposing them to non-participants" do
    owner = Factories.user
    participant = Factories.user
    stranger = Factories.user
    shared_chat = ChatSession.create!(user: owner, title: "Shared launch")
    shared_chat.chat_participants.create!(user: participant, role: "member")
    message = ChatMessage.create!(
      chat_session: shared_chat,
      role: "user",
      content: { "text" => "sharedneedle launch details" }
    )
    ChatMessageSearchIndex.insert(message)

    sign_in_as(participant)
    get "/api/v1/app/search", params: { query: "sharedneedle", types: [ "chat" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "chat", "id" => message.id))

    sign_in_as(stranger)
    get "/api/v1/app/search", params: { query: "sharedneedle", types: [ "chat" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to be_empty
  end

  context "when the first full-text matches are inaccessible" do
    before do
      stub_const("Api::V1::App::SearchController::FTS_BATCH_SIZE", 2)
      stub_const("Api::V1::App::SearchController::MAX_FTS_BATCHES", 2)
    end

    it "caps candidate batches when chat matches are not accessible" do
      hidden = ChatSession.create!(user: Factories.user)
      visible = ChatSession.create!(user: user)
      messages = [ hidden, hidden, hidden, visible, ChatSession.create!(user: user) ].each_with_index.map do |chat, index|
        message = chat.messages.create!(role: "user", content: { "text" => "needle" }, created_at: index.minutes.ago)
        ChatMessageSearchIndex.insert(message)
        message
      end

      get "/api/v1/app/search", params: { query: "needle", types: [ "chat" ] }

      expect(response).to have_http_status(:ok)
      expect(results).to contain_exactly(include("id" => messages[3].id))
    end

    it "caps candidate batches when indexed jobs are not accessible" do
      hidden = Factories.repository
      jobs = [ hidden, hidden, hidden, repository, repository ].each_with_index.map do |repo, index|
        job = Factories.job_record(repository: repo, issue_number: index + 1, issue_title: "needle", created_at: index.minutes.ago)
        GlobalSearch::JobIndex.upsert(job)
        job
      end

      get "/api/v1/app/search", params: { query: "needle", types: [ "job" ] }

      expect(response).to have_http_status(:ok)
      expect(results).to contain_exactly(include("id" => jobs[3].id))
    end
  end

  it "excludes soft-deleted chat messages from chat results" do
    chat_session = ChatSession.create!(user: user, repository: repository, title: "Launch chat")
    kept_message = ChatMessage.create!(chat_session: chat_session, role: "user", content: { "text" => "deploy kept" })
    deleted_message = ChatMessage.create!(chat_session: chat_session, role: "user", content: { "text" => "deploy cleared" })
    [ kept_message, deleted_message ].each { |message| ChatMessageSearchIndex.insert(message) }
    deleted_message.soft_delete_by!(user)

    get "/api/v1/app/search", params: { query: "deploy", types: [ "chat" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(
      include(
        "type" => "chat",
        "id" => kept_message.id,
        "path" => chat_path(chat_session, message_id: kept_message.id),
        "total_match_count" => 1
      )
    )
    expect(results.to_s).not_to include("cleared")
  end

  it "excludes messages from soft-deleted chat sessions while cleanup is pending" do
    kept_chat = ChatSession.create!(user: user, repository: repository, title: "Kept chat")
    deleted_chat = ChatSession.create!(user: user, repository: repository, title: "Deleted chat")
    kept_message = ChatMessage.create!(chat_session: kept_chat, role: "user", content: { "text" => "deploy kept" })
    orphaned_message = ChatMessage.create!(chat_session: deleted_chat, role: "user", content: { "text" => "deploy orphaned" })
    [ kept_message, orphaned_message ].each { |message| ChatMessageSearchIndex.insert(message) }
    deleted_chat.soft_delete_by!(user)

    get "/api/v1/app/search", params: { query: "deploy", types: [ "chat" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(
      include(
        "type" => "chat",
        "id" => kept_message.id,
        "title" => "Kept chat"
      )
    )
    expect(ChatMessage.active.exists?(orphaned_message.id)).to be(true)
    expect(results.to_s).not_to include("orphaned")
  end

  it "excludes hidden chats from chat results" do
    visible_chat = ChatSession.create!(user: user, repository: repository, title: "Visible chat")
    owner = Factories.user
    hidden_chat = ChatSession.create!(user: owner, conversation_kind: "group", title: "Hidden chat")
    hidden_chat.chat_participants.create!(user: user, role: "member", hidden_at: Time.current)
    visible_message = ChatMessage.create!(chat_session: visible_chat, role: "user", content: { "text" => "deploy visible" })
    hidden_message = ChatMessage.create!(chat_session: hidden_chat, role: "user", content: { "text" => "deploy hidden" })
    [ visible_message, hidden_message ].each { |message| ChatMessageSearchIndex.insert(message) }

    get "/api/v1/app/search", params: { query: "deploy", types: [ "chat" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(
      include("type" => "chat", "id" => visible_message.id, "title" => "Visible chat")
    )
    expect(results.to_s).not_to include("hidden")
  end

  it "does not leak indexed records that no longer belong to the current user" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "other", name: "private")
    other_job = Factories.job_record(user: other_user, repository: other_repo, issue_title: "Private deploy")
    GlobalSearch::JobIndex.upsert(other_job)

    get "/api/v1/app/search", params: { query: "deploy" }

    expect(response).to have_http_status(:ok)
    expect(results).to eq([])
  end

  it "pages past a bounded batch of higher-ranked inaccessible job matches" do
    job = Factories.job_record(user: user, repository: repository, issue_title: "Accessible needle job")
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "other", name: "ranked")
    inaccessible_jobs = 3.times.map do |index|
      Factories.job_record(
        user: other_user,
        repository: other_repo,
        issue_title: "Inaccessible needle #{index}",
        issue_body: "needle " * 10
      )
    end
    (inaccessible_jobs + [ job ]).each { |record| GlobalSearch::JobIndex.upsert(record) }
    stub_const("Api::V1::App::SearchController::FTS_BATCH_SIZE", 3)

    get "/api/v1/app/search", params: { query: "needle", types: [ "job" ], limit: 1 }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "job", "id" => job.id))
  end

  it "uses q as an encoded filter AST when query is present" do
    queued_job = Factories.job_record(user: user, repository: repository, issue_title: "Deploy queued job", state: "queued")
    closed_job = Factories.job_record(user: user, repository: repository, issue_title: "Deploy closed job", state: "closed")
    [ queued_job, closed_job ].each { |job| GlobalSearch::JobIndex.upsert(job) }
    tree = { "and" => [ { "field" => "state", "op" => "is", "value" => "closed" } ] }

    get "/api/v1/app/search", params: { query: "deploy", q: filter_q(tree), types: [ "job" ], controls: 1 }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "job", "id" => closed_job.id))
    expect(parse_body.fetch("filter")).to eq(tree)
  end

  it "uses the job filter schema and narrows jobs by state" do
    queued_job = Factories.job_record(user: user, repository: repository, issue_title: "Deploy queued job", state: "queued")
    running_job = Factories.job_record(user: user, repository: repository, issue_title: "Deploy running job", state: "running")
    [ queued_job, running_job ].each { |job| GlobalSearch::JobIndex.upsert(job) }
    tree = { "and" => [ { "field" => "state", "op" => "is", "value" => "running" } ] }

    get "/api/v1/app/search", params: { query: "deploy", q: filter_q(tree), types: [ "job" ], controls: 1 }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "job", "id" => running_job.id))
    expect(parse_body.dig("controls", "filter_schema").map { |field| field.fetch("field") }).to include("state", "priority", "repository_id")
  end

  it "uses the epic filter schema and narrows epics by state" do
    backlog_epic = Factories.epic(user: user, repository: repository, title: "Deploy backlog epic", state: "backlog")
    active_epic = Factories.epic(user: user, repository: repository, title: "Deploy active epic", state: "in_progress")
    [ backlog_epic, active_epic ].each { |epic| GlobalSearch::EpicIndex.upsert(epic) }
    tree = { "and" => [ { "field" => "state", "op" => "is", "value" => "in_progress" } ] }

    get "/api/v1/app/search", params: { query: "deploy", q: filter_q(tree), types: [ "epic" ], controls: 1 }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "epic", "id" => active_epic.id))
    expect(parse_body.dig("controls", "filter_schema").map { |field| field.fetch("field") }).to include("state", "repository_id", "created_at")
  end

  it "uses the chat filter schema and narrows chats by repository" do
    other_repository = Factories.repository(user: user, owner: "acme", name: "other")
    matching_session = ChatSession.create!(user: user, repository: repository, title: "Deploy chat")
    matching_message = ChatMessage.create!(chat_session: matching_session, role: "user", content: { "text" => "deploy chat" })
    other_session = ChatSession.create!(user: user, repository: other_repository, title: "Other deploy chat")
    other_message = ChatMessage.create!(chat_session: other_session, role: "user", content: { "text" => "deploy chat" })
    [ matching_message, other_message ].each { |message| ChatMessageSearchIndex.insert(message) }
    tree = { "and" => [ { "field" => "repository_id", "op" => "is", "value" => repository.id } ] }

    get "/api/v1/app/search", params: { query: "deploy", q: filter_q(tree), types: [ "chat" ], controls: 1 }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "chat", "id" => matching_message.id, "repository_slug" => "acme/widgets"))
    expect(parse_body.dig("controls", "filter_schema").map { |field| field.fetch("field") }).to include("repository_id", "created_at", "updated_at")
  end

  it "adds identity-provider status to a page of chat results in one batched call" do
    chat = ChatSession.create!(user: user, repository: repository, title: "Decorated chat")
    message = ChatMessage.create!(chat_session: chat, role: "user", content: { "text" => "badgeneedle" })
    ChatMessageSearchIndex.insert(message)
    provider = Class.new do
      include Syrus::Plugin::ChatIdentityProvider
      define_singleton_method(:chat_status_contributions) do |chat_sessions:, user:|
        { chat_sessions.first.id => { badges: [ { kind: "agent", id: 7, name: "Ada" } ] } }
      end
    end
    allow(provider).to receive(:chat_status_contributions).and_call_original
    Syrus::PluginRegistry.register_direct(:chat_identity_provider, provider)

    get "/api/v1/app/search", params: { query: "badgeneedle", types: [ "chat" ] }

    expect(results).to contain_exactly(include("id" => message.id, "badges" => [ { "kind" => "agent", "id" => 7, "name" => "Ada" } ]))
    expect(provider).to have_received(:chat_status_contributions).once
  end

  it "offers plugin chat chips only for chat-only searches and removes them on teardown" do
    chip_class = Class.new(Filters::Chips::Base) do
      filter_name "coworker_id"
      label "Coworker"
      bucket :fk
      operators :is
    end
    stub_const("TestCoworkerFilterChip", chip_class)
    teardown = Filters.register_chips(subject: :chat_message, chips: { "coworker_id" => "TestCoworkerFilterChip" })

    get "/api/v1/app/search", params: { query: "deploy", types: [ "chat" ], controls: 1 }
    expect(parse_body.dig("controls", "filter_schema").pluck("field")).to include("coworker_id")

    get "/api/v1/app/search", params: { query: "deploy", types: [ "job" ], controls: 1 }
    expect(parse_body.dig("controls", "filter_schema").pluck("field")).not_to include("coworker_id")

    get "/api/v1/app/search", params: { query: "deploy", controls: 1 }
    expect(parse_body.dig("controls", "filter_schema").pluck("field")).not_to include("coworker_id")

    teardown.call
    expect(Filters::Registry.fields(subject: :chat_message)).not_to include("coworker_id")
  ensure
    teardown&.call
  end

  it "narrows chat results by provider and mode through the chat session" do
    matching_session = ChatSession.create!(user: user, repository: repository, title: "Codex coding chat", chat_provider: "codex", mode: "coding")
    matching_message = ChatMessage.create!(chat_session: matching_session, role: "user", content: { "text" => "deploy chat" })
    provider_mismatch = ChatSession.create!(user: user, repository: repository, title: "Claude coding chat", chat_provider: "claude", mode: "coding")
    provider_mismatch_message = ChatMessage.create!(chat_session: provider_mismatch, role: "user", content: { "text" => "deploy chat" })
    mode_mismatch = ChatSession.create!(user: user, repository: repository, title: "Codex planning chat", chat_provider: "codex", mode: "planning")
    mode_mismatch_message = ChatMessage.create!(chat_session: mode_mismatch, role: "user", content: { "text" => "deploy chat" })
    [ matching_message, provider_mismatch_message, mode_mismatch_message ].each { |message| ChatMessageSearchIndex.insert(message) }
    tree = {
      "and" => [
        { "field" => "chat_provider", "op" => "is", "value" => "codex" },
        { "field" => "mode", "op" => "is", "value" => "coding" }
      ]
    }

    get "/api/v1/app/search", params: { query: "deploy", q: filter_q(tree), types: [ "chat" ], controls: 1 }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "chat", "id" => matching_message.id))
    schema = parse_body.dig("controls", "filter_schema").index_by { |field| field.fetch("field") }
    expect(schema.keys).to include("chat_provider", "mode")
    values = schema.fetch("chat_provider").fetch("values")
    expect(values.pluck("value")).to match_array(User.chat_providers)
    expect(values).to include(
      { "value" => "claude", "label" => "Claude" },
      { "value" => "codex", "label" => "Codex" }
    )
    expect(schema.fetch("mode").fetch("values")).to include(
      { "value" => "planning", "label" => "Planning" },
      { "value" => "coding", "label" => "Coding" },
      { "value" => "local", "label" => "Local" }
    )
  end

  it "treats mode-less chats as planning when filtering chat results" do
    mode_less_session = ChatSession.create!(user: user, repository: repository, title: "Default planning chat", mode: nil)
    mode_less_message = ChatMessage.create!(chat_session: mode_less_session, role: "user", content: { "text" => "deploy chat" })
    planning_session = ChatSession.create!(user: user, repository: repository, title: "Explicit planning chat", mode: "planning")
    planning_message = ChatMessage.create!(chat_session: planning_session, role: "user", content: { "text" => "deploy chat" })
    coding_session = ChatSession.create!(user: user, repository: repository, title: "Coding chat", mode: "coding")
    coding_message = ChatMessage.create!(chat_session: coding_session, role: "user", content: { "text" => "deploy chat" })
    [ mode_less_message, planning_message, coding_message ].each { |message| ChatMessageSearchIndex.insert(message) }
    tree = { "and" => [ { "field" => "mode", "op" => "is", "value" => "planning" } ] }

    get "/api/v1/app/search", params: { query: "deploy", q: filter_q(tree), types: [ "chat" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(
      include("type" => "chat", "id" => mode_less_message.id),
      include("type" => "chat", "id" => planning_message.id)
    )
  end

  it "applies common created_at filters to supported result types" do
    older_job = Factories.job_record(user: user, repository: repository, issue_title: "Deploy old job", created_at: 5.days.ago)
    newer_job = Factories.job_record(user: user, repository: repository, issue_title: "Deploy new job", created_at: 1.hour.ago)
    [ older_job, newer_job ].each { |job| GlobalSearch::JobIndex.upsert(job) }
    tree = { "and" => [ { "field" => "created_at", "op" => "after", "value" => 1.day.ago.iso8601 } ] }

    get "/api/v1/app/search", params: { query: "deploy", q: filter_q(tree), types: [ "job" ] }

    expect(response).to have_http_status(:ok)
    expect(results).to contain_exactly(include("type" => "job", "id" => newer_job.id))
  end

  it "preserves relevance ordering after filters are applied" do
    weaker_job = Factories.job_record(
      user: user,
      repository: repository,
      issue_title: "Weaker matching deploy job",
      issue_body: "deploy transcript",
      state: "running"
    )
    stronger_job = Factories.job_record(
      user: user,
      repository: repository,
      issue_title: "Stronger matching deploy job",
      issue_body: "deploy deploy deploy transcript",
      state: "running"
    )
    excluded_job = Factories.job_record(
      user: user,
      repository: repository,
      issue_title: "Excluded deploy job",
      issue_body: "deploy deploy deploy deploy transcript",
      state: "queued"
    )
    [ weaker_job, stronger_job, excluded_job ].each { |job| GlobalSearch::JobIndex.upsert(job) }
    tree = { "and" => [ { "field" => "state", "op" => "is", "value" => "running" } ] }

    get "/api/v1/app/search", params: { query: "deploy", q: filter_q(tree), types: [ "job" ] }

    expect(response).to have_http_status(:ok)
    expect(results.map { |row| row.fetch("id") }).to eq([ stronger_job.id, weaker_job.id ])
  end

  it "omits indexed Jobs hidden by an origin visibility restriction" do
    user.update!(global_role: "user")
    visible = Factories.job_record(user: user, repository: repository, issue_title: "Deploy visible job")
    hidden = Factories.job_record(
      user: user,
      repository: repository,
      issue_title: "Deploy hidden job",
      origin: "private_tasks",
      origin_id: "7"
    )
    [ visible, hidden ].each { |job| GlobalSearch::JobIndex.upsert(job) }

    with_job_visibility_restriction(origin: "private_tasks", visible_origin_ids: []) do
      get "/api/v1/app/search", params: { query: "deploy", types: [ "job" ] }

      expect(response).to have_http_status(:ok)
      expect(results).to contain_exactly(include("type" => "job", "id" => visible.id))
    end
  end

  def prepare_search_tables
    SearchRecord.connection.execute("DROP TABLE IF EXISTS job_fts")
    SearchRecord.connection.execute("DROP TABLE IF EXISTS epic_fts")
    SearchRecord.connection.execute("DROP TABLE IF EXISTS chat_message_fts")
    SearchRecord.connection.execute("DROP TABLE IF EXISTS chat_search_metadata")
    SearchRecord.connection.execute("DROP TABLE IF EXISTS test_identity_fts")
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE job_fts
      USING fts5(
        title,
        body,
        job_id UNINDEXED,
        user_id UNINDEXED,
        repository_id UNINDEXED,
        state UNINDEXED,
        created_at UNINDEXED,
        tokenize = 'porter unicode61'
      )
    SQL
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE epic_fts
      USING fts5(
        title,
        description,
        epic_id UNINDEXED,
        user_id UNINDEXED,
        repository_id UNINDEXED,
        state UNINDEXED,
        created_at UNINDEXED,
        tokenize = 'porter unicode61'
      )
    SQL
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
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE test_identity_fts
      USING fts5(
        name,
        suite_name,
        file_path,
        test_identity_id UNINDEXED,
        user_id UNINDEXED,
        repository_id UNINDEXED,
        last_status UNINDEXED,
        last_seen_at UNINDEXED,
        tokenize = 'porter unicode61'
      )
    SQL
  end
end
