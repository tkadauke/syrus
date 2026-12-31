require "rails_helper"

RSpec.describe Whiteboard::PayloadContributor do
  let_it_be(:repo) { Factories.repository }
  let_it_be(:chat) { ChatSession.create!(repository: repo, user: repo.user) }

  def board(elements)
    Whiteboard::Board.for!(chat).replace_elements!(elements)
  end

  it "omits the scene unless the request asked for it" do
    board([ { "id" => "a" } ])

    payload = described_class.chat_payload(chat_session: chat, context: { params: {} })

    expect(payload).to eq({})
  end

  it "serializes the scene when include_whiteboard is present" do
    board([ { "id" => "a" } ])

    payload = described_class.chat_payload(chat_session: chat, context: { params: { include_whiteboard: "1" } })

    expect(payload[:whiteboard][:loaded]).to be(true)
    expect(payload[:whiteboard][:elements]).to eq([ { "id" => "a" } ])
  end

  it "reports an empty loaded scene when the chat has no whiteboard yet" do
    payload = described_class.chat_payload(chat_session: chat, context: { params: { include_whiteboard: "1" } })

    expect(payload[:whiteboard][:loaded]).to be(true)
    expect(payload[:whiteboard][:elements]).to eq([])
  end

  it "contributes its path and snapshot count" do
    Whiteboard::Snapshot.create_from_scene!(
      chat_session: chat, name: "One",
      scene: { "elements" => [], "appState" => {}, "files" => {} },
      kind: "manual"
    )

    expect(described_class.chat_payload_paths(chat_session: chat))
      .to eq(app_whiteboard_path: "/api/v1/app/chats/#{chat.id}/whiteboard")
    expect(described_class.chat_payload_counts(chat_session: chat)).to eq(whiteboard_snapshot_count: 1)
    expect(described_class.chat_payload_counts(chat_session: chat, context: { params: { include_whiteboard: "1" } }))
      .to eq(whiteboard_snapshot_count: 1)
  end

  it "uses an existence query until the whiteboard is requested" do
    expect(described_class.chat_payload_counts(chat_session: chat)).to include(whiteboard_snapshot_count: 0)
    2.times { Whiteboard::Snapshot.create_from_scene!(chat_session: chat, scene: { "elements" => [] }, kind: "manual") }

    # An unopened tab needs only presence, even for a long snapshot history.
    queries = []
    record = ->(event) { queries << event.payload[:sql] }
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") do
      expect(described_class.chat_payload_counts(chat_session: chat)).to include(whiteboard_snapshot_count: 1)
    end
    reads = queries.grep(/whiteboard_snapshots/i).grep(/\bSELECT\b/i)
    expect(reads.grep(/\bCOUNT\s*\(/i)).to be_empty
    expect(reads).to all(match(/\b(?:LIMIT|EXISTS)\b/i)), "An unopened whiteboard must not load the full snapshot history"
    expect(described_class.chat_payload_counts(chat_session: chat, context: { params: { include_whiteboard: "1" } }))
      .to include(whiteboard_snapshot_count: 2)
  end
end
