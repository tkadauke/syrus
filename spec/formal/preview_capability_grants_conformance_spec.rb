require "rails_helper"

# DB-backed conformance for PreviewCapabilityGrants. The scope examples use
# the real authority queries; the interleaving uses separate connections and
# the real conditional consume! update.
RSpec.describe "PreviewCapabilityGrants model conformance", :ci_only do
  self.use_transactional_tests = false

  let(:email) { "preview-grant-conformance-#{SecureRandom.hex(6)}@example.com" }
  let(:user) { User.create!(email_address: email, password: "supersecret") }
  let(:repository) { Factories.repository(user: user) }
  let(:chat) { ChatSession.create!(user: user, repository: repository) }
  let(:panel) { PreviewPanel.create!(chat_session: chat, title: "Conformance") }
  let(:viewer_id) { SecureRandom.hex(8) }
  let(:authority) { authority_for(panel:, viewer_id:) }
  let(:capability) { PreviewSession::Capability.parse("network", url: "https://api.example.com/x", method: "GET") }

  before { allow(User).to receive(:chat_providers).and_return(%w[claude]) }

  after do
    complete_memory_offboarding!(User.find_by(email_address: email)) if User.exists?(email_address: email)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def authority_for(panel:, viewer_id:)
    token = PreviewPanel::AccessToken.issue(panel, mode: "interactive", viewer_id: viewer_id)
    PreviewSession::GrantAuthority.for_token(user:, token:)
  end

  def denied?(authority, requested_capability = capability)
    authority.authorize!(requested_capability)
    false
  rescue PreviewSession::GrantAuthority::Denied => error
    error.code == :not_granted
  end

  it "matches duration, identity, capability and deterministic repository scopes" do
    once = authority.grant!(capability, "once")
    expect(authority.authorize!(capability)).to eq(once)
    expect(denied?(authority)).to be(true)

    expired = authority.grant!(capability, "once")
    expired.update_columns(expires_at: Time.current)
    expect(expired.consume!).to be(false)

    session_grant = authority.grant!(capability, "session")
    other_viewer = authority_for(panel:, viewer_id: SecureRandom.hex(8))
    other_panel = PreviewPanel.create!(chat_session: chat, title: "Other")
    same_viewer_elsewhere = authority_for(panel: other_panel, viewer_id:)
    other_scope = PreviewSession::Capability.parse("network", url: "https://api.example.com/x", method: "POST")
    expect(authority.authorize!(capability)).to eq(session_grant)
    expect(other_viewer.allowed?(capability)).to be(false)
    expect(same_viewer_elsewhere.allowed?(capability)).to be(false)
    expect(authority.allowed?(other_scope)).to be(false)

    current_repository = Factories.repository(user:, name: "preview-current")
    chat.chat_attachments.create!(attachable: current_repository, attached_at: 1.hour.from_now)
    current_authority = authority_for(panel:, viewer_id:)
    always = current_authority.grant!(capability, "always")
    expect(always.repository).to eq(current_repository)

    repositoryless_chat = ChatSession.create!(user:)
    repositoryless_panel = PreviewPanel.create!(chat_session: repositoryless_chat, title: "No repository")
    repositoryless_authority = authority_for(panel: repositoryless_panel, viewer_id: SecureRandom.hex(8))
    chat_grant = repositoryless_authority.grant!(capability, "always")
    expect(chat_grant.repository).to be_nil
    expect(repositoryless_authority.allowed?(capability)).to be(true)
    expect(current_authority.allowed?(capability)).to be(true)
  ensure
    # Repository teardown only destroys attached chats in this nontransactional spec.
    repositoryless_chat&.destroy!
  end

  it "allows exactly one of two concurrent consumers to claim a once grant" do
    grant = authority.grant!(capability, "once")
    results = Queue.new
    callers = 2.times.map do
      lambda do |barrier|
        barrier.wait(:before_consume)
        results << PreviewCapabilityGrant.find(grant.id).consume!
      end
    end

    run_concurrent_writers(callers)

    expect(2.times.map { results.pop }).to contain_exactly(true, false)
    expect(grant.reload.consumed_at).to be_present
  end
end
