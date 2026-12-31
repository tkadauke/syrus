require "rails_helper"

RSpec.describe ChatScratchpadItem, type: :model do
  it "requires content" do
    chat = ChatSession.create!(user: Factories.user)
    item = described_class.new(chat_session: chat, content: "   ", position: 0)

    expect(item).not_to be_valid
    expect(item.errors.where(:content, :blank)).to be_present
  end

  it "allows blank text when stored draft content carries attachments" do
    chat = ChatSession.create!(user: Factories.user)
    attachment = create_attachment(chat)
    item = described_class.new(
      chat_session: chat,
      content: JSON.generate("text" => "", "attachments" => [ { "id" => attachment.id } ]),
      position: 0
    )

    expect(item).to be_valid
    expect(item.text).to eq("")
    expect(item.draft_content.attachments).to contain_exactly(include("id" => attachment.id, "name" => "shot.png"))
  end

  it "treats legacy plain-string content as text-only draft content" do
    chat = ChatSession.create!(user: Factories.user)
    item = described_class.new(chat_session: chat, content: "Draft idea", position: 0)

    expect(item.text).to eq("Draft idea")
    expect(item.draft_content.attachments).to eq([])
  end

  it "broadcasts controls after commit" do
    chat = ChatSession.create!(user: Factories.user)
    allow(AppEvents).to receive(:broadcast).and_call_original

    described_class.create!(chat_session: chat, content: "Draft idea", position: 0)
    expect(AppEvents).to have_received(:broadcast).with(hash_including(
      user: chat.user, resource: "chat", id: chat.id, changed: include("controls")
    ))
  end

  describe ".ordered" do
    it "orders by position then id" do
      chat = ChatSession.create!(user: Factories.user)
      b = described_class.create!(chat_session: chat, content: "B", position: 1)
      a = described_class.create!(chat_session: chat, content: "A", position: 0)
      c = described_class.create!(chat_session: chat, content: "C", position: 1)

      expect(described_class.ordered.to_a).to eq([ a, b, c ])
    end
  end

  def create_attachment(chat)
    chat.chat_file_attachments.build(name: "shot.png", mime_type: "image/png", byte_size: 3, checksum: "pending").tap do |attachment|
      attachment.file.attach(io: StringIO.new("png"), filename: "shot.png", content_type: "image/png")
      attachment.save!
    end
  end
end
