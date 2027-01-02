require "rails_helper"

RSpec.describe ChatMessageSearchIndex do
  let_it_be(:user) { Factories.user }
  let_it_be(:other_user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user) }
  let_it_be(:other_repo) { Factories.repository(user: other_user) }
  let_it_be(:session) { ChatSession.create!(repository: repo, user: user) }
  let_it_be(:other_session) { ChatSession.create!(repository: other_repo, user: other_user) }

  before do
    allow(AppEvents).to receive(:broadcast)
    prepare_search_tables
  end

  it "restores missing rows with batch-sized query costs and skips rearchived sessions" do
    chat = ChatSession.create!(user:)
    add_messages = lambda do |count|
      count.times.map do
        chat.messages.create!(role: "user", content: { "text" => "archipelago" }, skip_turn_trigger: true)
      end
    end
    restore_queries = lambda do
      statements = []
      collect = lambda do |event|
        sql = event.payload[:sql]
        statements << sql if sql.match?(/chat_sessions|chat_messages|chat_message_fts|chat_search_metadata/)
      end
      ActiveSupport::Notifications.subscribed(collect, "sql.active_record") { described_class.restore_session!(chat.id) }
      statements.size
    end

    first = add_messages.call(1)
    baseline = restore_queries.call
    more = add_messages.call(25)
    expect(restore_queries.call).to be <= baseline
    expect(described_class.search("archipelago", chat_session_ids: [ chat.id ], limit: 50).pluck(:chat_message_id))
      .to match_array((first + more).map(&:id))

    chat.soft_delete_by!(user)
    described_class.delete_for_chat_session(chat.id)
    described_class.restore_session!(chat.id)
    expect(described_class.search("archipelago", chat_session_ids: [ chat.id ])).to be_empty
  end

  it "inserts a chat message and finds it by FTS query" do
    message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "Remember the deploy checklist for search." }
    )

    described_class.insert(message)

    results = described_class.search("deploy", chat_session_ids: [ session.id ])

    expect(results.length).to eq(1)
    expect(results.first).to include(
      chat_message_id: message.id,
      chat_session_id: session.id,
      user_id: user.id,
      role: "user"
    )
    expect(results.first[:snippet]).to include("<mark>deploy</mark>")
  end

  it "pages matching candidates without requiring a session id array" do
    messages = 3.times.map do |index|
      ChatMessage.create!(
        chat_session: session,
        role: "user",
        content: { "text" => "candidate needle #{index}" },
        created_at: index.minutes.ago
      ).tap { |message| described_class.insert(message) }
    end

    first_page = described_class.search_candidates("needle", limit: 2)
    second_page = described_class.search_candidates("needle", limit: 2, offset: 2)

    expect(first_page.length).to eq(2)
    expect(second_page.map { |row| row.fetch(:chat_message_id) }).to eq([ messages.last.id ])
  end

  it "indexes only readable text from canonical assistant content" do
    message = ChatMessage.create!(
      chat_session: session,
      role: "assistant",
      content: [
        { "type" => "thinking", "thinking" => "secret deployment reasoning" },
        { "type" => "text", "text" => "First deployment line.\n" },
        { "type" => "tool_use", "name" => "inspect_repo", "input" => {} },
        { "type" => "text", "text" => "Second readable line." }
      ]
    )

    described_class.insert(message)

    snippet = described_class.search("deployment", chat_session_ids: [ session.id ]).sole.fetch(:snippet)
    expect(snippet).to include("First <mark>deployment</mark> line.\nSecond readable line.")
    expect(snippet).not_to include("[{", '"type"', "thinking", "secret", "\\n")
  end

  it "skips inserting when the message's chat session no longer exists" do
    message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "Indexed after the chat was deleted." }
    )
    # Simulate the deletion race: an IndexChatMessageJob loaded the
    # message just before the chat (and its rows) were hard-deleted and
    # ChatSessionCleanupJob purged the index. Re-inserting now would
    # orphan an FTS row forever.
    session.destroy!

    expect { described_class.insert(message) }.not_to raise_error

    expect(described_class.search("deleted", chat_session_ids: [ session.id ])).to be_empty
  end

  it "skips inserting when the message's chat session is soft-deleted" do
    message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "Indexed after the chat was soft-deleted." }
    )
    session.soft_delete_by!(user)

    expect { described_class.insert(message) }.not_to raise_error

    expect(described_class.search("deleted", chat_session_ids: [ session.id ])).to be_empty
  end

  it "uses active messages in active chat sessions as the canonical rebuild eligibility scope" do
    active_message = ChatMessage.create!(chat_session: session, role: "user", content: { "text" => "active search message" })
    deleted_message = ChatMessage.create!(chat_session: session, role: "user", content: { "text" => "deleted search message" })
    deleted_message.soft_delete_by!(user)

    deleted_session = ChatSession.create!(repository: repo, user: user)
    deleted_session_message = ChatMessage.create!(chat_session: deleted_session, role: "assistant", content: { "text" => "deleted chat message" })
    deleted_session.soft_delete_by!(user)

    orphaned_session = ChatSession.create!(repository: repo, user: user)
    orphaned_message = ChatMessage.create!(chat_session: orphaned_session, role: "user", content: { "text" => "orphaned search message" })
    ChatSession.where(id: orphaned_session.id).delete_all

    expect(described_class.search_eligible_scope).to contain_exactly(active_message)
    expect(described_class.search_database_rebuild_units).to eq(1)
    expect(described_class.search_database_integrity_repair_needed?).to be(true)

    described_class.insert(active_message)

    expect(described_class.search_database_integrity_repair_needed?).to be(false)
    expect(described_class.indexed?(active_message.id)).to be(true)
    expect(described_class.indexed?(deleted_message.id)).to be(false)
    expect(described_class.indexed?(deleted_session_message.id)).to be(false)
    expect(described_class.indexed?(orphaned_message.id)).to be(false)
  end

  it "rechecks the active chat session when a rebuild message is deleted mid-batch" do
    message = ChatMessage.create!(chat_session: session, role: "user", content: { "text" => "delete during rebuild" })
    task = MaintenanceTask.new(batch_size: 10, checkpoint: {})
    chat_session = session
    actor = user
    deleted = false
    task.define_singleton_method(:checkpoint_will_change!) do
      next if deleted

      chat_session.soft_delete_by!(actor)
      deleted = true
    end

    described_class.search_database_rebuild_batch(task: task, reason: "integrity_repair")

    expect(described_class.indexed?(message.id)).to be(false)
    expect(described_class.search("rebuild", chat_session_ids: [ session.id ])).to be_empty
    expect(task.checkpoint["chats_done"]).to be(true)
    expect(described_class.search_database_integrity_repair_needed?).to be(false)
  end

  it "scopes results to the requested chat sessions" do
    own_message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "wal search scope" }
    )
    other_message = ChatMessage.create!(
      chat_session: other_session,
      role: "user",
      content: { "text" => "wal search scope" }
    )
    described_class.insert(own_message)
    described_class.insert(other_message)

    results = described_class.search("scope", chat_session_ids: [ session.id ])

    expect(results.map { |row| row[:chat_message_id] }).to eq([ own_message.id ])
  end

  it "can scope results to accessible chat session ids instead of owner user id" do
    own_message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "participant scoped search" }
    )
    other_message = ChatMessage.create!(
      chat_session: other_session,
      role: "user",
      content: { "text" => "participant scoped search" }
    )
    described_class.insert(own_message)
    described_class.insert(other_message)

    results = described_class.search("participant", chat_session_ids: [ other_session.id ])

    expect(results.map { |row| row[:chat_message_id] }).to eq([ other_message.id ])
  end

  it "merges ranked session matches across authorization batches" do
    now = Time.current
    rows = 501.times.map do |index|
      {
        user_id: user.id,
        title: "Batch chat #{index}",
        chat_provider: session.chat_provider,
        artifacts: {},
        created_at: now,
        updated_at: now
      }
    end
    inserted = ChatSession.insert_all!(rows, returning: %w[id])
    session_ids = inserted.rows.flatten.map(&:to_i)
    first_batch_chat = ChatSession.find(session_ids.first)
    second_batch_chat = ChatSession.find(session_ids.last)
    weaker = ChatMessage.create!(chat_session: first_batch_chat, role: "assistant", content: { "text" => "batchneedle result" })
    stronger = ChatMessage.create!(chat_session: second_batch_chat, role: "assistant", content: { "text" => "batchneedle batchneedle batchneedle result" })
    unauthorized = ChatMessage.create!(chat_session: other_session, role: "assistant", content: { "text" => "batchneedle batchneedle private" })
    [ weaker, stronger, unauthorized ].each { |message| described_class.insert(message) }
    authorized_scope = ChatSession.where(id: session_ids).select(:id)

    first_page = described_class.matching_chat_session_page("batchneedle", chat_session_ids: authorized_scope, limit: 1, offset: 0)
    second_page = described_class.matching_chat_session_page("batchneedle", chat_session_ids: authorized_scope, limit: 1, offset: 1)

    expect(first_page).to eq(chat_session_ids: [ second_batch_chat.id ], total: 2)
    expect(second_page).to eq(chat_session_ids: [ first_batch_chat.id ], total: 2)
  end

  it "returns no results without an explicit chat-session scope" do
    message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "unscoped private search" }
    )
    described_class.insert(message)

    expect(described_class.search("unscoped")).to be_empty
  end

  it "matches unquoted words as independent AND terms" do
    matching_message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "bar release foo" }
    )
    partial_message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "foo only" }
    )
    described_class.insert(matching_message)
    described_class.insert(partial_message)

    results = described_class.search("foo bar", chat_session_ids: [ session.id ])

    expect(results.map { |row| row[:chat_message_id] }).to eq([ matching_message.id ])
  end

  it "preserves quoted phrases" do
    phrase_message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "foo bar release" }
    )
    reordered_message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "bar foo release" }
    )
    described_class.insert(phrase_message)
    described_class.insert(reordered_message)

    results = described_class.search('"foo bar"', chat_session_ids: [ session.id ])

    expect(results.map { |row| row[:chat_message_id] }).to eq([ phrase_message.id ])
  end

  it "mixes independent terms with quoted phrases" do
    matching_message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "foo release bar baz" }
    )
    scattered_message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "foo bar release baz" }
    )
    described_class.insert(matching_message)
    described_class.insert(scattered_message)

    results = described_class.search('foo "bar baz"', chat_session_ids: [ session.id ])

    expect(results.map { |row| row[:chat_message_id] }).to eq([ matching_message.id ])
  end

  it "treats hyphenated queries as FTS literals" do
    message = ChatMessage.create!(
      chat_session: session,
      role: "user",
      content: { "text" => "Review JOB-1 search behavior" }
    )
    described_class.insert(message)

    results = described_class.search("JOB-1", chat_session_ids: [ session.id ])

    expect(results.map { |row| row[:chat_message_id] }).to eq([ message.id ])
  end

  it "orders more relevant matches first using BM25 rank" do
    weaker = ChatMessage.create!(
      chat_session: session,
      role: "assistant",
      content: { "text" => "needle deployment" }
    )
    stronger = ChatMessage.create!(
      chat_session: session,
      role: "assistant",
      content: { "text" => "needle needle needle deployment" }
    )
    described_class.insert(weaker)
    described_class.insert(stronger)

    results = described_class.search("needle", chat_session_ids: [ session.id ])

    expect(results.map { |row| row[:chat_message_id] }).to start_with(stronger.id, weaker.id)
    expect(results.first[:rank]).to be < results.second[:rank]
  end

  it "sets WAL mode and normal synchronous mode on the search connection" do
    connection = SearchRecord.connection

    expect(connection.select_value("PRAGMA journal_mode")).to eq("wal")
    expect(connection.select_value("PRAGMA synchronous")).to eq(1)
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

  describe ".delete_for_chat_session" do
    it "does nothing when the search database has no chat_message_fts table" do
      session_id = session.id
      SearchRecord.connection.execute("DROP TABLE chat_message_fts")
      queries = []
      capture = ->(*args) { queries << args.last.fetch(:sql) }

      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        described_class.delete_for_chat_session(session_id)
      end

      expect(queries.grep(/(?:FROM|INTO|UPDATE) ["`]?chat_message_fts/i)).to be_empty
    ensure
      prepare_search_tables
    end

    it "does not swallow a statement error whose message says no such table when the table exists" do
      allow(SearchRecord.connection).to receive(:select_values).and_raise(
        ActiveRecord::StatementInvalid, "no such table: something_else"
      )

      expect { described_class.delete_for_chat_session(session.id) }.to raise_error(ActiveRecord::StatementInvalid)
    end
  end
end
