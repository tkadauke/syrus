require "rails_helper"

RSpec.describe DesignDocs::WorkspaceTabs do
  let_it_be(:user) { Factories.user }
  let_it_be(:chat_session) { ChatSession.create!(user: user, title: "Design chat") }

  def create_doc(title, origin: nil)
    DesignDocs::Create.call(
      user: user, attributes: { title: title, markdown: "Body", origin_chat_session_id: origin&.id }
    ).design_doc
  end

  def message_reads
    reads = []
    capture = lambda do |event|
      sql = event.payload[:sql]
      reads << event.payload if sql.match?(/\bFROM [`"]?chat_messages\b/i)
    end
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { yield }
    reads
  end

  it "declares a closeable chat workspace tab" do
    expect(described_class.workspace_tabs).to include(
      a_hash_including(
        id: "design_docs.chat",
        label: "Design Docs",
        component: "design_docs/WorkspaceDesignDocs",
        closable: true
      )
    )
  end

  it "is available and exposes payload data when the chat has an originated visible design doc" do
    doc = create_doc("Plan", origin: chat_session)

    expect(described_class.available_for?(chat_session)).to be(true)
    tab = described_class.workspace_tabs(chat_session).find { |entry| entry.fetch(:id) == "design_docs.chat" }
    expect(tab.fetch(:data)).to include(
      design_doc_ids: [ doc.id ],
      originated_design_doc_ids: [ doc.id ],
      attached_design_doc_ids: [],
      design_docs: [ include(id: doc.id, display_id: doc.display_id, title: "Plan") ]
    )
  end

  it "does not scan chat messages when availability is proven by an originated design doc" do
    create_doc("Plan", origin: chat_session)
    chat_session.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "Large unrelated body" } ])

    reads = message_reads do
      expect(described_class.available_for?(chat_session)).to be(true)
    end
    expect(reads).to be_empty
  end

  it "does not scan chat messages when the user can see no design docs" do
    chat_session.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "See DOC-1" } ])
    reads = message_reads do
      expect(described_class.available_for?(chat_session)).to be(false)
      expect(described_class.workspace_data(chat_session)).to include(design_doc_ids: [])
    end
    expect(reads).to be_empty
  end

  it "is available for visible DOC references mentioned in chat messages" do
    doc = create_doc("Referenced")
    chat_session.messages.create!(role: "user", content: { "text" => "Discuss #{doc.display_id}" })

    expect(described_class.available_for?(chat_session)).to be(true)
    tab = described_class.workspace_tabs(chat_session).find { |entry| entry.fetch(:id) == "design_docs.chat" }
    expect(tab.dig(:data, :attached_design_doc_ids)).to eq([ doc.id ])
  end

  it "declares explicit document tabs when multiple design docs belong to the chat" do
    first = create_doc("First", origin: chat_session)
    second = create_doc("Second", origin: chat_session)

    tabs = described_class.workspace_tabs(chat_session)

    expect(tabs).to match_array([ first, second ].map do |doc|
      a_hash_including(
        id: "design_docs.chat.#{doc.id}", label: doc.display_id, data: include(design_doc_id: doc.id),
        component: "design_docs/WorkspaceDesignDocs", closable: true
      )
    end)
  end

  it "does not parse unrelated chat messages while looking for DOC references" do
    doc = create_doc("Referenced")
    chat_session.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "Discuss #{doc.display_id}" } ])

    rows_read = lambda do
      reads = message_reads do
        expect(described_class.referenced_design_doc_ids(chat_session)).to eq([ doc.id ])
      end
      reads.sum { |read| read.fetch(:row_count) }
    end

    expect {
      chat_session.messages.create!(role: "user", content: { "text" => "A large message without references" })
    }.not_to change { rows_read.call }
  end

  it "is hidden when the chat has no visible design docs" do
    expect(described_class.available_for?(chat_session)).to be(false)
  end
end
