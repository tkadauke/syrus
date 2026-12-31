require "rails_helper"
require "tmpdir"

RSpec.describe PreviewSession do
  describe PreviewSession::Policy do
    it "defaults to interactive and rejects unknown modes" do
      expect(described_class.for(nil).mode).to eq("interactive")
      expect(described_class.normalize_mode("bogus")).to eq("interactive")
      expect { described_class.for("bogus") }.to raise_error(ArgumentError)
    end

    it "static disables scripts and sandboxes everything" do
      policy = described_class.for("static")
      expect(policy.allows_scripts?).to be(false)
      expect(policy.iframe_sandbox).to eq("")
      expect(policy.content_security_policy).to include("script-src 'none'")
      expect(policy.content_security_policy).to match(/(\A|; )sandbox\z/)
    end

    it "interactive enables scripts only and keeps brokered capabilities denied" do
      policy = described_class.for("interactive")
      csp = policy.content_security_policy
      expect(policy.iframe_sandbox).to eq("allow-scripts")
      expect(csp).to include("script-src", "connect-src 'none'", "form-action 'none'", "frame-src 'none'", "worker-src 'none'")
      expect(csp).to include("sandbox allow-scripts")
      expect(csp).not_to include("allow-same-origin")
      expect(csp[/script-src[^;]*/]).not_to match(/https?:|\*/)
      expect(policy.permissions_policy).to include("camera=()", "geolocation=()", "microphone=()")
    end

    it "emits the full header set from one place" do
      headers = described_class.for("static").response_headers
      expect(headers.keys).to include("Content-Security-Policy", "Permissions-Policy", "Referrer-Policy", "X-Content-Type-Options")
      expect(headers["Referrer-Policy"]).to eq("no-referrer")
      expect(headers["X-Content-Type-Options"]).to eq("nosniff")
    end
  end

  describe PreviewSession::PathJail do
    it "normalises ordinary paths" do
      expect(described_class.normalize("/css/./app.css")).to eq("css/app.css")
      expect(described_class.normalize("/")).to eq("")
    end

    it "forbids traversal, NUL bytes and backslashes" do
      [ "/../x", "/a/%2e%2e/x", "/a%2F..%2Fx", "/a%00b", "/a\\b" ].each do |path|
        expect { described_class.normalize(path) }.to raise_error(PreviewSession::Forbidden), path
      end
    end
  end

  describe PreviewSession::ContentSource::Directory do
    it "serves files and rejects symlinks that escape the root" do
      Dir.mktmpdir do |root|
        Dir.mktmpdir do |outside|
          File.write(File.join(root, "index.html"), "<h1>ok</h1>")
          File.write(File.join(outside, "secret.txt"), "secret")
          File.symlink(File.join(outside, "secret.txt"), File.join(root, "link.txt"))
          File.symlink(outside, File.join(root, "dir"))
          source = described_class.new(root)

          expect(source.read("index.html").body).to eq("<h1>ok</h1>")
          expect(source.read("missing.html")).to be_nil
          expect { source.read("link.txt") }.to raise_error(PreviewSession::Forbidden)
          expect { source.read("dir/secret.txt") }.to raise_error(PreviewSession::Forbidden)
        end
      end
    end
  end

  describe PreviewSession::ForPanel do
    let_it_be(:user) { Factories.user }
    let_it_be(:chat) { ChatSession.create!(user: user, repository: Factories.repository(user: user)) }
    let_it_be(:panel) { PreviewPanel.create!(chat_session: chat, title: "Mock", visibility: "private") }

    before { allow(User).to receive(:chat_providers).and_return(%w[claude]) }

    it "binds the version, entry file, scope and mode immutably" do
      version = panel.create_version!({ "index.html" => "<h1>v1</h1>", "css/a.css" => "a{}" })
      panel.create_version!("index.html" => "<h1>v2</h1>")

      session = described_class.build(panel, version: version, mode: nil)

      expect(session).to be_frozen
      expect(session.revision).to eq(version.id)
      expect(session.access_scope).to eq("token")
      expect(session.execution_mode).to eq("interactive")
      expect(session.expires_at).to be > Time.current
      expect(session.resolve("/").body).to eq("<h1>v1</h1>")
      expect(session.resolve("/css/a.css").content_type).to eq("text/css")
      expect(session.resolve("/nope.js")).to be_nil
      expect { session.resolve("/../x") }.to raise_error(PreviewSession::Forbidden)
    end

    it "inherits a fixed expiry instead of renewing it per request" do
      version = panel.create_version!("index.html" => "<h1>x</h1>")
      fixed = 5.minutes.from_now

      session = described_class.build(panel, version: version, expires_at: fixed)

      expect(session.expires_at).to eq(fixed)
      expect(session.expired?(fixed + 1.second)).to be(true)
    end

    it "maps public panels to a public scope without expiry and honours static mode" do
      panel.update!(visibility: "public")
      version = panel.create_version!("index.html" => "<h1>x</h1>")

      session = described_class.build(panel, version: version, mode: "static")

      expect(session.access_scope).to eq("public")
      expect(session.expires_at).to be_nil
      expect(session.execution_mode).to eq("static")
    end
  end
end

RSpec.describe PreviewPanel::Payload do
  it "exposes the default execution mode and per-mode iframe sandbox from the policy" do
    user = Factories.user
    allow(User).to receive(:chat_providers).and_return(%w[claude])
    chat = ChatSession.create!(user: user, repository: Factories.repository(user: user))
    panel = PreviewPanel.create!(chat_session: chat, title: "Mock")

    json = described_class.new(panel).as_json

    expect(json[:execution_mode]).to eq("interactive")
    expect(json[:execution_modes]).to eq("static" => "", "interactive" => "allow-scripts")
  end
end
