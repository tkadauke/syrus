require "rails_helper"

RSpec.describe PreviewSession::GrantAuthority do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }
  let_it_be(:panel) { PreviewPanel.create!(chat_session: chat_session, title: "Sketch") }
  let(:viewer_id) { SecureRandom.hex(8) }
  let(:token) { PreviewPanel::AccessToken.issue(panel, mode: "interactive", viewer_id: viewer_id) }
  let(:authority) { described_class.for_token(user: user, token: token) }
  let(:api) { PreviewSession::Capability.parse("network", url: "https://api.example.com/x", method: "GET") }

  before { allow(User).to receive(:chat_providers).and_return(%w[claude]) }

  def denied_code
    yield
    nil
  rescue described_class::Denied => e
    e.code
  end

  describe ".for_token" do
    it "refuses garbage, expired, static and viewer-less tokens" do
      expect(denied_code { described_class.for_token(user: user, token: "forged") }).to eq(:invalid_token)
      static = PreviewPanel::AccessToken.issue(panel, mode: "static", viewer_id: viewer_id)
      expect(denied_code { described_class.for_token(user: user, token: static) }).to eq(:static_mode)
      anonymous = PreviewPanel::AccessToken.issue(panel, mode: "interactive")
      expect(denied_code { described_class.for_token(user: user, token: anonymous) }).to eq(:invalid_token)

      expired = token
      travel_to((PreviewPanel::AccessToken::TTL + 1.minute).from_now) do
        expect(denied_code { described_class.for_token(user: user, token: expired) }).to be_present
      end
    end

    it "does not let a user who cannot see the chat authorize anything for it" do
      stranger = Factories.user(email_address: "stranger@example.com")

      expect(denied_code { described_class.for_token(user: stranger, token: token) }).to eq(:not_found)
    end
  end

  describe "once grants" do
    it "authorize exactly one use and cannot be replayed" do
      authority.grant!(api, "once")

      expect(authority.allowed?(api)).to be(false)
      expect(authority.authorize!(api)).to be_a(PreviewCapabilityGrant)
      expect(denied_code { authority.authorize!(api) }).to eq(:not_granted)
    end

    it "lose to a concurrent use of the same grant" do
      grant = authority.grant!(api, "once")

      expect(grant.consume!).to be(true)
      expect(PreviewCapabilityGrant.find(grant.id).consume!).to be(false)
    end

    it "go stale after a short window" do
      grant = authority.grant!(api, "once")

      travel_to((PreviewCapabilityGrant::ONCE_TTL + 1.second).from_now) do
        expect(denied_code { authority.authorize!(api) }).to eq(:not_granted)
        expect(grant.consume!).to be(false)
      end
    end

    it "are bound to the viewer that was granted them" do
      authority.grant!(api, "once")
      other_token = PreviewPanel::AccessToken.issue(panel, mode: "interactive", viewer_id: SecureRandom.hex(8))

      other = described_class.for_token(user: user, token: other_token)
      expect(denied_code { other.authorize!(api) }).to eq(:not_granted)
    end
  end

  describe "session grants" do
    it "cover repeated use by the same viewer, even after a reload mints a new token" do
      authority.grant!(api, "session")
      reloaded = described_class.for_token(user: user, token: PreviewPanel::AccessToken.issue(panel, mode: "interactive", viewer_id: viewer_id))

      expect(authority.authorize!(api)).to be_present
      expect(reloaded.authorize!(api)).to be_present
    end

    it "do not leak to another viewer, another panel, another method or another origin" do
      authority.grant!(api, "session")

      other_viewer = described_class.for_token(user: user, token: PreviewPanel::AccessToken.issue(panel, mode: "interactive", viewer_id: SecureRandom.hex(8)))
      other_panel = PreviewPanel.create!(chat_session: chat_session, title: "Other")
      elsewhere = described_class.for_token(user: user, token: PreviewPanel::AccessToken.issue(other_panel, mode: "interactive", viewer_id: viewer_id))

      expect(other_viewer.allowed?(api)).to be(false)
      expect(elsewhere.allowed?(api)).to be(false)
      expect(authority.allowed?(PreviewSession::Capability.parse("network", url: "https://api.example.com/x", method: "POST"))).to be(false)
      expect(authority.allowed?(PreviewSession::Capability.parse("network", url: "https://other.example.com/x", method: "GET"))).to be(false)
    end

    it "expire with the session token" do
      authority.grant!(api, "session")

      travel_to((PreviewPanel::AccessToken::TTL + 1.minute).from_now) do
        expect(authority.allowed?(api)).to be(false)
      end
    end
  end

  describe "always grants" do
    it "persist for the user and repository across panels, chats and viewers" do
      authority.grant!(api, "always")
      next_chat = ChatSession.create!(user: user, repository: repository)
      next_panel = PreviewPanel.create!(chat_session: next_chat, title: "Later")
      later = described_class.for_token(user: user, token: PreviewPanel::AccessToken.issue(next_panel, mode: "interactive", viewer_id: SecureRandom.hex(8)))

      expect(later.allowed?(api)).to be(true)
    end

    it "are scoped to the repository" do
      authority.grant!(api, "always")
      other_repository = Factories.repository(user: user, name: "other-repo")
      other_chat = ChatSession.create!(user: user, repository: other_repository)
      other_panel = PreviewPanel.create!(chat_session: other_chat, title: "Elsewhere")
      other = described_class.for_token(user: user, token: PreviewPanel::AccessToken.issue(other_panel, mode: "interactive", viewer_id: SecureRandom.hex(8)))

      expect(other.allowed?(api)).to be(false)
    end

    it "bind to the chat's deterministic current repository" do
      first_repository = repository
      current_repository = Factories.repository(user: user, name: "current-repo")
      chat_session.chat_attachments.create!(attachable: current_repository, attached_at: 1.hour.from_now)

      grant = authority.grant!(api, "always")

      expect(grant.repository).to eq(current_repository)
      expect(grant.repository).not_to eq(first_repository)
    end

    it "are not visible to another user, and a revoked grant stops authorizing" do
      grant = authority.grant!(api, "always")
      stranger = Factories.user(email_address: "stranger@example.com")
      expect(PreviewCapabilityGrant.live.where(user_id: stranger.id)).to be_empty

      grant.revoke!
      expect(authority.allowed?(api)).to be(false)
    end
  end

  it "reports only standing device and asset grants" do
    authority.grant!(PreviewSession::Capability.parse("camera"), "session")
    authority.grant!(PreviewSession::Capability.parse("microphone"), "once")
    authority.grant!(PreviewSession::Capability.parse("external_asset", url: "https://cdn.example.com/a.css"), "always")

    expect(authority.device_features).to eq([ "camera" ])
    expect(authority.asset_origins).to eq([ "https://cdn.example.com" ])
  end

  it "rejects unknown durations" do
    expect(denied_code { authority.grant!(api, "forever") }).to eq(:invalid_duration)
  end
end
