require "rails_helper"

RSpec.describe RuntimeSessions::Operation do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let(:session) do
    RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Stub", state: "starting", primary: true)
  end

  before { stub_const("#{described_class}::HEARTBEAT_INTERVAL", 0.01.seconds) }

  # A kill could land inside the heartbeat's row-lock transaction and leave
  # the connection it shares with other threads mid-transaction.
  it "stops the heartbeat by signalling it, never by killing it" do
    expect_any_instance_of(Thread).not_to receive(:kill)

    result = described_class.new(session: session, kind: :startup).call { sleep 0.05 }

    expect(result).to be_succeeded
    expect(described_class.background_threads).to be_empty
  end

  it "lists the threads of a timed-out call until the provider finishes" do
    release = Queue.new
    result = described_class.new(session: session, kind: :startup, timeout: 0.01.seconds).call { release.pop }
    expect(result).to be_timed_out

    threads = described_class.background_threads
    expect(threads.size).to be >= 2

    release << true
    threads.each { |thread| thread.join(5) }
    expect(described_class.background_threads).to be_empty
  ensure
    release << true if release
  end
end
