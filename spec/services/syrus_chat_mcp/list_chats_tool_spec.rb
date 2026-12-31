require "rails_helper"

RSpec.describe Mcp::Tools::ListChatsTool do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, title: "Current chat") }

  def server
    MCP::Server.new(
      name: "syrus-chat-sidecar",
      tools: [ described_class ],
      server_context: { chat_session: chat_session }
    )
  end

  def call_tool(arguments = {})
    raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "list_chats", arguments: arguments } }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def response_payload(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  def add_message(session, role: "user", text: "hello")
    ChatMessage.create!(chat_session: session, role: role, content: { text: text })
  end

  it "returns recent chats for the current user with compact navigation context" do
    older_repo = Factories.repository(user: user, owner: "acme", name: "api")
    older = ChatSession.create!(user: user, repository: older_repo, title: nil, updated_at: 2.hours.ago)
    newer = ChatSession.create!(user: user, title: "Epic #42 follow-up", updated_at: 1.hour.ago)
    hidden = ChatSession.create!(user: user, title: "Hidden", hidden_at: Time.current, updated_at: Time.current)
    deleted = ChatSession.create!(user: user, title: "Deleted", updated_at: Time.current)
    deleted.soft_delete_by!(user)
    ChatSession.create!(user: Factories.user, title: "Other user's chat", updated_at: Time.current)

    add_message(older)
    add_message(older, role: "assistant", text: "world")
    add_message(newer)
    add_message(hidden)
    chat_session.touch(time: 3.hours.ago)

    response = call_tool
    payload = response_payload(response)
    chats = payload.fetch(:chats)

    expect(response[:result][:isError]).to be_falsey
    expect(chats.map { |chat| chat[:id] }).to eq([ newer.id, older.id, chat_session.id ])
    expect(chats.map { |chat| chat[:id] }).not_to include(hidden.id)
    expect(chats.map { |chat| chat[:id] }).not_to include(deleted.id)
    expect(chats.first).to include(
      title: "Epic #42 follow-up",
      mode: "planning",
      repository_id: nil,
      repository: nil,
      message_count: 1,
      attached_jobs_count: 0,
      attached_jobs: []
    )
    expect(chats.second).to include(
      title: "api",
      mode: "planning",
      repository_id: older_repo.id,
      repository: "acme/api",
      message_count: 2,
      attached_jobs_count: 0,
      attached_jobs: []
    )
    expect(chats.second[:updated_at]).to be_present
    expect(payload.fetch(:pagination)).to include(
      page: 1,
      per_page: 20,
      total_count: 3,
      total_pages: 1,
      has_next_page: false
    )
  end

  it "defaults regular chats to global and resolves an explicit contributed named scope" do
    coworker_chat = ChatSession.create!(user:, title: "Maya chat", updated_at: 1.minute.ago)
    allow(ChatIdentityContributions).to receive(:group_ownership).and_call_original
    allow(ChatIdentityContributions).to receive(:group_ownership).with(user:).and_return([ {
      "key" => "test-coworkers",
      "chat_session_ids" => [ coworker_chat.id ],
      "named_scopes" => [ { "name" => "Maya", "chat_session_ids" => [ coworker_chat.id ] } ]
    } ])

    global = response_payload(call_tool)
    named = response_payload(call_tool(scope: "maya"))

    expect(global).to include(scope: "global")
    expect(global.fetch(:chats).pluck(:id)).to include(chat_session.id)
    expect(global.fetch(:chats).pluck(:id)).not_to include(coworker_chat.id)
    expect(named).to include(scope: "Maya")
    expect(named.fetch(:chats).pluck(:id)).to eq([ coworker_chat.id ])
  end

  it "includes chats where the current user is a participant but not the owner" do
    owner = Factories.user
    shared = ChatSession.create!(user: owner, title: "Shared operator room", updated_at: 1.minute.ago)
    ChatParticipant.create!(chat_session: shared, user: user, role: "member")
    hidden_shared = ChatSession.create!(user: owner, title: "Hidden shared", hidden_at: Time.current, updated_at: Time.current)
    ChatParticipant.create!(chat_session: hidden_shared, user: user, role: "member", hidden_at: Time.current)
    deleted_shared = ChatSession.create!(user: owner, title: "Deleted shared", updated_at: Time.current)
    ChatParticipant.create!(chat_session: deleted_shared, user: user, role: "member")
    deleted_shared.soft_delete_by!(owner)
    non_participant = ChatSession.create!(user: owner, title: "Private room", updated_at: Time.current)

    add_message(shared)

    payload = response_payload(call_tool)
    chat_ids = payload.fetch(:chats).map { |chat| chat[:id] }

    expect(chat_ids).to include(shared.id)
    expect(chat_ids).not_to include(hidden_shared.id, deleted_shared.id, non_participant.id)
    expect(payload.fetch(:chats).find { |chat| chat[:id] == shared.id }).to include(
      title: "Shared operator room",
      message_count: 1
    )
  end

  it "does not load full message rows to compute compact message counts" do
    50.times { |i| add_message(chat_session, text: "large transcript #{i}") }

    queries = capture_sql do
      expect(response_payload(call_tool).fetch(:chats).sole).to include(message_count: 50)
    end

    expect(queries.grep(/SELECT (?:[`"]?chat_messages[`"]?\.)?\* FROM [`"]?chat_messages\b/i)).to be_empty
  end

  it "returns attached Job summaries without per-chat Job lookups" do
    job = Factories.job_record(
      user: user,
      repository: repository,
      issue_title: "Fix widget exports",
      issue_number: 77,
      state: "running"
    )
    ChatAttachment.create!(chat_session: chat_session, attachable: job)

    single = capture_sql do
      expect(response_payload(call_tool(per_page: 4)).fetch(:chats).sole).to include(attached_jobs_count: 1)
    end
    first_attached = nil
    3.times do |i|
      session = ChatSession.create!(user: user, title: "Job chat #{i}", updated_at: i.minutes.ago)
      attached = Factories.job_record(
        user: user,
        repository: repository,
        issue_title: "Attached #{i}",
        issue_number: 100 + i,
        state: "queued"
      )
      first_attached = attached if i.zero?
      ChatAttachment.create!(chat_session: session, attachable: attached)
    end

    queries = capture_sql do
      payload = response_payload(call_tool(per_page: 4))
      first = payload.fetch(:chats).first

      expect(first).to include(
        attached_jobs_count: 1,
        attached_jobs: [
          {
            id: first_attached.id,
            slug: first_attached.slug,
            title: "Attached 0",
            state: "queued",
            repository_id: repository.id,
            repository: repository.slug
          }
        ]
      )
    end

    job_reads = /SELECT .*FROM [`"]?jobs\b/i
    expect(queries.grep(job_reads).size).to be <= single.grep(job_reads).size
  end

  it "filters by effective planning mode and attached Job presence" do
    planning_with_job = ChatSession.create!(user: user, title: "Filed plan", mode: "planning", updated_at: 3.minutes.ago)
    nil_mode_without_job = ChatSession.create!(user: user, title: "Loose plan", mode: nil, updated_at: 2.minutes.ago)
    coding = ChatSession.create!(user: user, title: "Coding chat", mode: "coding", updated_at: 1.minute.ago)
    job = Factories.job_record(user: user, repository: repository, issue_title: "Filed work", issue_number: 78)
    ChatAttachment.create!(chat_session: planning_with_job, attachable: job)

    planning_payload = response_payload(call_tool(mode: "planning"))
    expect(planning_payload.fetch(:chats).map { |chat| chat[:id] }).to include(planning_with_job.id, nil_mode_without_job.id, chat_session.id)
    expect(planning_payload.fetch(:chats).map { |chat| chat[:id] }).not_to include(coding.id)
    expect(planning_payload.fetch(:chats).all? { |chat| chat[:mode] == "planning" }).to be(true)

    without_jobs = response_payload(call_tool(mode: "planning", has_attached_jobs: false))
    expect(without_jobs.fetch(:chats).map { |chat| chat[:id] }).to include(nil_mode_without_job.id, chat_session.id)
    expect(without_jobs.fetch(:chats).map { |chat| chat[:id] }).not_to include(planning_with_job.id)
  end

  it "filters by attached Job id" do
    matching = ChatSession.create!(user: user, title: "Specific Job chat", updated_at: 1.minute.ago)
    other = ChatSession.create!(user: user, title: "Other Job chat", updated_at: 2.minutes.ago)
    job = Factories.job_record(user: user, repository: repository, issue_title: "Specific work", issue_number: 79)
    other_job = Factories.job_record(user: user, repository: repository, issue_title: "Other work", issue_number: 80)
    ChatAttachment.create!(chat_session: matching, attachable: job)
    ChatAttachment.create!(chat_session: other, attachable: other_job)

    payload = response_payload(call_tool(job_id: job.id))

    expect(payload.fetch(:chats).map { |chat| chat[:id] }).to eq([ matching.id ])
    expect(payload.fetch(:chats).first[:attached_jobs].first).to include(
      id: job.id,
      slug: job.slug,
      title: "Specific work",
      state: job.state,
      repository: repository.slug
    )
  end

  it "rejects invalid discovery filters" do
    expect(call_tool(mode: "debug")[:result][:content].first[:text]).to include("value at `/mode` is not one of")
    expect(call_tool(job_id: "nope")[:result][:content].first[:text]).to include("value at `/job_id` is not an integer")
    expect(call_tool(job_id: -1)[:result][:content].first[:text]).to include("job_id must be a positive integer")
    expect(call_tool(has_attached_jobs: "maybe")[:result][:content].first[:text]).to include("value at `/has_attached_jobs` is not a boolean")
  end

  it "paginates sessions by most recently updated first" do
    chat_session.touch(time: 1.day.ago)

    25.times do |i|
      ChatSession.create!(user: user, title: "Chat #{i}", updated_at: i.minutes.ago)
    end

    first_page = response_payload(call_tool)
    second_page = response_payload(call_tool(page: 2, per_page: 10))

    expect(first_page.fetch(:chats).size).to eq(20)
    expect(first_page.fetch(:chats).map { |chat| chat[:title] }).to eq((0..19).map { |i| "Chat #{i}" })
    expect(first_page.fetch(:chats).map { |chat| chat[:id] }).not_to include(chat_session.id)
    expect(first_page.fetch(:pagination)).to include(
      page: 1,
      per_page: 20,
      total_count: 26,
      total_pages: 2,
      has_next_page: true
    )

    expect(second_page.fetch(:chats).map { |chat| chat[:title] }).to eq((10..19).map { |i| "Chat #{i}" })
    expect(second_page.fetch(:pagination)).to include(
      page: 2,
      per_page: 10,
      total_count: 26,
      total_pages: 3,
      has_next_page: true
    )
  end

  it "normalizes pagination inputs" do
    2.times do |i|
      ChatSession.create!(user: user, title: "Chat #{i}", updated_at: i.minutes.ago)
    end

    payload = response_payload(call_tool(page: 0, per_page: 200))

    expect(payload.fetch(:chats).size).to eq(3)
    expect(payload.fetch(:pagination)).to include(
      page: 1,
      per_page: 100,
      total_count: 3,
      total_pages: 1,
      has_next_page: false
    )
  end

  def capture_sql
    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      queries << sql unless payload[:name] == "SCHEMA" || sql.include?("sqlite_master")
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end
