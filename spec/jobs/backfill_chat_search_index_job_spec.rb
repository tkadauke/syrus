require "rails_helper"

RSpec.describe BackfillChatSearchIndexJob do
  let_it_be(:repo) { Factories.repository }
  let_it_be(:session) { ChatSession.create!(repository: repo, user: repo.user) }

  before do
    allow(AppEvents).to receive(:broadcast)
    prepare_search_tables
    stub_const("#{described_class}::BATCH_SIZE", 2)
  end

  it "processes messages in batches and records progress" do
    first = ChatMessage.create!(chat_session: session, role: "user", content: { "text" => "first searchable" })
    second = ChatMessage.create!(chat_session: session, role: "assistant", content: { "text" => "second searchable" })
    tool = ChatMessage.create!(chat_session: session, role: "tool_use", content: { "name" => "inspect_repo" })
    third = ChatMessage.create!(chat_session: session, role: "user", content: { "text" => "third searchable" })

    described_class.perform_now

    expect(indexed_message_ids).to eq([ first.id, second.id, third.id ])
    expect(metadata_value("last_backfilled_id")).to eq(third.id.to_s)
    expect(metadata_value("indexed_chat_message:#{tool.id}")).to be_nil
  end

  it "resumes from the last backfilled id and skips messages already indexed" do
    already_indexed = ChatMessage.create!(chat_session: session, role: "user", content: { "text" => "already indexed" })
    pending = ChatMessage.create!(chat_session: session, role: "assistant", content: { "text" => "pending index" })
    ChatMessageSearchIndex.insert(already_indexed)
    write_metadata("last_backfilled_id", "0")

    expect(indexed_message_ids.count(already_indexed.id)).to eq(1)

    expect {
      described_class.perform_now
    }.to change { indexed_message_ids.count(pending.id) }.from(0).to(1)

    expect(indexed_message_ids.count(already_indexed.id)).to eq(1)

    expect(metadata_value("last_backfilled_id")).to eq(pending.id.to_s)
  end

  it "is idempotent on re-run" do
    message = ChatMessage.create!(chat_session: session, role: "user", content: { "text" => "once only" })

    described_class.perform_now

    expect {
      described_class.perform_now
    }.not_to change { indexed_message_ids.count(message.id) }
  end

  it "repairs stale assistant rows despite indexed markers and cursor state, then becomes idempotent" do
    message = ChatMessage.create!(
      chat_session: session,
      role: "assistant",
      content: [
        { "type" => "thinking", "thinking" => "hidden repairneedle" },
        { "type" => "text", "text" => "Readable repairneedle result" }
      ]
    )
    connection = SearchRecord.connection
    connection.exec_insert(
      "INSERT INTO chat_message_fts (content, user_id, chat_session_id, chat_message_id, role, created_at) VALUES (?, ?, ?, ?, ?, ?)",
      "BackfillChatSearchIndexJobSpec Stale Row",
      [ bind(JSON.generate(message.content)), bind(repo.user_id), bind(session.id), bind(message.id), bind("assistant"), bind(message.created_at.iso8601) ]
    )
    write_metadata("indexed_chat_message:#{message.id}", Time.current.iso8601)
    write_metadata("last_backfilled_id", message.id.to_s)

    described_class.perform_now

    snippet = ChatMessageSearchIndex.search("repairneedle", chat_session_id: session.id).sole.fetch(:snippet)
    expect(snippet).to eq("Readable <mark>repairneedle</mark> result")
    expect(metadata_value(ChatMessageSearchIndex::CONTENT_VERSION_KEY)).to eq(ChatMessageSearchIndex::CONTENT_VERSION)

    expect { described_class.perform_now }.not_to change {
      SearchRecord.connection.select_value("SELECT COUNT(*) FROM chat_message_fts WHERE chat_message_id = #{message.id}")
    }
  end

  it "recovers an interrupted repair with a reindexing marker and stale cursor" do
    message = ChatMessage.create!(
      chat_session: session,
      role: "assistant",
      content: [ { "type" => "text", "text" => "Recovered interruptionneedle result" } ]
    )
    write_metadata(ChatMessageSearchIndex::CONTENT_VERSION_KEY, ChatMessageSearchIndex::CONTENT_VERSION_REINDEXING)
    write_metadata("last_backfilled_id", message.id.to_s)

    described_class.perform_now

    expect(ChatMessageSearchIndex.search("interruptionneedle", chat_session_id: session.id)).to contain_exactly(
      include(chat_message_id: message.id, snippet: "Recovered <mark>interruptionneedle</mark> result")
    )
    expect(metadata_value(ChatMessageSearchIndex::CONTENT_VERSION_KEY)).to eq(ChatMessageSearchIndex::CONTENT_VERSION)
  end

  it "indexes an oversized message prefix without loading a batch of message bodies" do
    stub_const("SearchIndexWriteLimits::MAX_ROW_BYTES", 40)
    message = ChatMessage.create!(chat_session: session, role: "user", content: { "text" => "searchable prefix #{'x' * 100} omitted" })

    expect(Rails.logger).to receive(:warn).with(/Search index text truncated.*record_id=#{message.id}/)
    described_class.perform_now

    expect(indexed_message_ids).to include(message.id)
    expect(ChatMessageSearchIndex.search("searchable", chat_session_id: session.id)).not_to be_empty
    expect(ChatMessageSearchIndex.search("omitted", chat_session_id: session.id)).to be_empty
  end

  context "when the first search index write fails" do
    let_it_be(:message) { session.messages.create!(role: "user", content: { "text" => "retryneedle" }) }

    def with_failed_insert(error, cause: nil)
      pending = true
      allow(SearchRecord.connection).to receive(:exec_insert).and_wrap_original do |original, sql, *args, **kwargs|
        if pending && sql.match?(/INSERT INTO chat_message_fts/i)
          pending = false
          raise error, cause: cause
        end
        original.call(sql, *args, **kwargs)
      end
      yield
      expect(pending).to be(false), "expected a search index insert to exercise the failure"
    end

    it "retries transient SQLite busy errors" do
      with_failed_insert(ActiveRecord::StatementTimeout.new("database is locked")) do
        described_class.perform_now
      end
      expect(indexed_message_ids).to include(message.id)
    end

    it "does not retry a statement error that only says the database is locked in its message" do
      error = ActiveRecord::StatementInvalid.new("SQLite3::BusyException: database is locked")
      with_failed_insert(error) do
        expect { described_class.perform_now }.to raise_error(ActiveRecord::StatementInvalid) do |raised|
          expect(raised).to equal(error)
        end
      end
      expect(indexed_message_ids).not_to include(message.id)
    end

    it "retries when the cause is a SQLite busy exception" do
      with_failed_insert(ActiveRecord::StatementInvalid.new("wrapped"), cause: SQLite3::BusyException.new("busy")) do
        described_class.perform_now
      end
      expect(indexed_message_ids).to include(message.id)
    end
  end

  def indexed_message_ids
    SearchRecord.connection.select_values("SELECT chat_message_id FROM chat_message_fts ORDER BY chat_message_id").map(&:to_i)
  end

  def metadata_value(key)
    SearchRecord.connection.select_value(
      "SELECT value FROM chat_search_metadata WHERE key = ?",
      "BackfillChatSearchIndexJobSpec Metadata",
      [ bind(key) ]
    )
  end

  def write_metadata(key, value)
    SearchRecord.connection.exec_insert(
      "INSERT OR REPLACE INTO chat_search_metadata (key, value) VALUES (?, ?)",
      "BackfillChatSearchIndexJobSpec Write Metadata",
      [ bind(key), bind(value) ]
    )
  end

  def bind(value)
    ActiveRecord::Relation::QueryAttribute.new(nil, value, ActiveRecord::Type::Value.new)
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
