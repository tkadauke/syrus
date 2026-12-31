require "rails_helper"

RSpec.describe App::ChatHeaderBroadcasts do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user) }
  let(:events) { [] }

  before do
    chat_session
    allow(AppEvents).to receive(:broadcast) { |**event| events << event }
  end

  def headers
    events.select { |event| event[:changed] == [ "header" ] }
  end

  it "sends the header at once outside a coalescing block" do
    ChatAttachment.create!(chat_session: chat_session, attachable: repository)

    expect(headers).to contain_exactly(hash_including(user: user, id: chat_session.id))
  end

  it "sends one header per chat, from the chat's final state, when the block ends" do
    jobs = Array.new(2) { Factories.job(repository: repository, user: user) }
    events.clear

    described_class.coalescing do
      ChatAttachment.create!(chat_session: chat_session, attachable: repository)
      jobs.each { |job| ChatAttachment.create!(chat_session: chat_session, attachable: job) }

      expect(headers).to be_empty
    end

    expect(headers).to contain_exactly(
      hash_including(
        id: chat_session.id,
        payload: hash_including(chat: hash_including(repository: { id: repository.id, slug: repository.slug }))
      )
    )
  end

  it "still sends the recorded headers when the block raises" do
    expect {
      described_class.coalescing do
        ChatAttachment.create!(chat_session: chat_session, attachable: repository)
        raise ArgumentError, "boom"
      end
    }.to raise_error(ArgumentError, "boom")

    expect(headers).to contain_exactly(hash_including(id: chat_session.id))
  end

  it "flushes only at the outermost block" do
    described_class.coalescing do
      described_class.coalescing { ChatAttachment.create!(chat_session: chat_session, attachable: repository) }

      expect(headers).to be_empty
    end

    expect(headers).to contain_exactly(hash_including(id: chat_session.id))
  end
end
