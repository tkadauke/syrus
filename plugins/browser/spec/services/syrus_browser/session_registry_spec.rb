require "rails_helper"

RSpec.describe SyrusBrowser::SessionRegistry do
  let(:transports) { {} }

  before do
    described_class.session_factory = lambda do |key|
      transport = StringIO.new
      transports[key] = transport
      SyrusBrowser::Session.new(key, transport: transport)
    end
  end

  after do
    described_class.reset!
  end

  describe ".fetch" do
    it "spawns a session on first fetch for a run" do
      expect(described_class.fetch(1)).to be_a(SyrusBrowser::Session)
      expect(transports.fetch(1)).not_to be_closed
    end

    it "reuses the same session across calls for the same run" do
      session = described_class.fetch(1)

      expect(described_class.fetch(1)).to equal(session)
    end

    it "spawns a distinct session per run" do
      first = described_class.fetch(1)
      second = described_class.fetch(2)

      expect(second).not_to equal(first)
      expect(transports.fetch(2)).not_to equal(transports.fetch(1))
    end
  end

  describe ".kill" do
    it "closes and forgets the session for that run" do
      described_class.fetch(1)
      described_class.fetch(2)

      expect(transports.fetch(1)).not_to be_closed
      described_class.kill(1)
      expect(transports.fetch(1)).to be_closed
      expect(transports.fetch(2)).not_to be_closed
    end

    it "spawns a fresh session on the next fetch after kill" do
      original = described_class.fetch(1)
      described_class.kill(1)

      expect(described_class.fetch(1)).not_to equal(original)
      expect(transports.fetch(1)).not_to be_closed
    end

    it "is a no-op for a run with no session" do
      expect { described_class.kill(999) }.not_to raise_error
    end
  end

  describe ".kill_all" do
    it "closes every tracked session and clears the registry" do
      sessions = [ 1, 2 ].index_with { |key| described_class.fetch(key) }
      described_class.kill_all

      expect(transports.values).to all(be_closed)
      sessions.each do |key, original|
        expect(described_class.fetch(key)).not_to equal(original)
        expect(transports.fetch(key)).not_to be_closed
      end
    end
  end
end
