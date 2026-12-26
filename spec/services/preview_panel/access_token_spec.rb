require "rails_helper"

RSpec.describe PreviewPanel::AccessToken do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }
  let(:panel) { PreviewPanel.create!(chat_session: chat_session, title: "Widget preview") }
  let(:other_panel) { PreviewPanel.create!(chat_session: chat_session, title: "Other preview") }

  describe ".issue / .panel_id_for" do
    it "issues a token that resolves back to the panel's id" do
      token = described_class.issue(panel)

      expect(described_class.panel_id_for(token)).to eq(panel.id)
    end

    it "does not resolve a token issued for a different panel" do
      token = described_class.issue(other_panel)

      expect(described_class.panel_id_for(token)).to eq(other_panel.id)
      expect(described_class.panel_id_for(token)).not_to eq(panel.id)
    end

    it "exposes the fixed expiry the token was issued with" do
      token = described_class.issue(panel)

      expect(described_class.expires_at_for(token)).to be_within(5.seconds).of(described_class::TTL.from_now)
      expect(described_class.expires_at_for("garbage")).to be_nil
    end

    it "binds the token to a version, defaulting to the current one" do
      first = panel.create_version!("index.html" => "<h1>1</h1>")
      current = panel.create_version!("index.html" => "<h1>2</h1>")

      expect(described_class.version_id_for(described_class.issue(panel))).to eq(current.id)
      expect(described_class.version_id_for(described_class.issue(panel, version: first))).to eq(first.id)
      expect(described_class.version_id_for("garbage")).to be_nil
    end

    it "returns nil for a tampered token" do
      token = described_class.issue(panel)

      expect(described_class.panel_id_for("#{token}tampered")).to be_nil
    end

    it "returns nil for garbage input" do
      expect(described_class.panel_id_for("not-a-real-token")).to be_nil
    end

    it "returns nil for array or hash params" do
      expect(described_class.panel_id_for(["not-a-real-token"])).to be_nil
      expect(described_class.panel_id_for({ "token" => "not-a-real-token" })).to be_nil
    end

    it "returns nil for a blank token" do
      expect(described_class.panel_id_for(nil)).to be_nil
      expect(described_class.panel_id_for("")).to be_nil
    end

    it "is still valid just under the TTL" do
      token = nil
      freeze_time { token = described_class.issue(panel) }

      travel(described_class::TTL - 1.minute) do
        expect(described_class.panel_id_for(token)).to eq(panel.id)
      end
    end

    it "returns nil once the token has expired" do
      token = nil
      freeze_time { token = described_class.issue(panel) }

      travel(described_class::TTL + 1.minute) do
        expect(described_class.panel_id_for(token)).to be_nil
      end
    end
  end
end

RSpec.describe PreviewPanel::AccessToken, "capability claims" do
  let(:user) { Factories.user }
  let(:chat_session) { ChatSession.create!(user: user, repository: Factories.repository(user: user)) }
  let(:panel) { PreviewPanel.create!(chat_session: chat_session, title: "Widget preview") }

  it "binds the viewer, device features and asset origins for interactive tokens" do
    viewer = SecureRandom.hex(8)
    token = described_class.issue(panel, mode: "interactive", viewer_id: viewer, user_id: user.id, devices: %w[ camera root ], asset_origins: [ "https://cdn.example.com" ])

    expect(described_class.viewer_id_for(token)).to eq(viewer)
    expect(described_class.user_id_for(token)).to eq(user.id)
    expect(described_class.devices_for(token)).to eq([ "camera" ])
    expect(described_class.asset_origins_for(token)).to eq([ "https://cdn.example.com" ])
  end

  it "carries none of them on static tokens, and ignores a malformed viewer id" do
    static = described_class.issue(panel, mode: "static", viewer_id: SecureRandom.hex(8), devices: [ "camera" ])

    expect(described_class.viewer_id_for(static)).to be_nil
    expect(described_class.user_id_for(static)).to be_nil
    expect(described_class.devices_for(static)).to be_empty
    expect(described_class.viewer_id_for(described_class.issue(panel, viewer_id: "<script>"))).to be_nil
  end

  it "cannot be edited: a tampered token yields no claims" do
    token = described_class.issue(panel, viewer_id: SecureRandom.hex(8), devices: [ "camera" ])
    tampered = token.sub(/.\z/) { |char| char == "A" ? "B" : "A" }

    expect(described_class.devices_for(tampered)).to be_empty
    expect(described_class.viewer_id_for(tampered)).to be_nil
  end
end
