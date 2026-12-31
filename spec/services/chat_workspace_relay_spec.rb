require "rails_helper"
require "net/http"
require "socket"

RSpec.describe ChatWorkspaceRelay do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user) }
  let(:token) { SecureRandom.hex(32) }

  let(:relay_port) do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.ip_port
    server.close
    port
  end

  before do
    ENV["SYRUS_WORKSPACE_RELAY_PORT"] = relay_port.to_s
    described_class.start!
  end

  after do
    described_class.stop!
    described_class.relay_address = nil
    ENV.delete("SYRUS_WORKSPACE_RELAY_PORT")
  end

  def get_relay(path_with_query, bearer: token)
    uri = URI("http://127.0.0.1:#{relay_port}#{path_with_query}")
    req = Net::HTTP::Get.new(uri)
    req["Authorization"] = "Bearer #{bearer}" if bearer
    VCR.turned_off { Net::HTTP.start(uri.host, uri.port) { |http| http.request(req) } }
  end

  describe ".start!" do
    it "sets relay_address to host:port" do
      expect(described_class.relay_address).to eq("127.0.0.1:#{relay_port}")
    end

    it "is idempotent: a second call does not raise or change relay_address" do
      first = described_class.relay_address
      described_class.start!
      expect(described_class.relay_address).to eq(first)
    end

    it "survives a Zeitwerk-style reload: restores relay_address after EADDRINUSE" do
      # Simulate what Rails code-reloading does: the pre-reload server thread
      # survives (holding the port), while class-level ivars are wiped.
      # We stop the existing server cleanly, then hold the port externally to
      # guarantee EADDRINUSE on the next TCPServer.new call — no GC uncertainty.
      described_class.stop!
      external_hold = TCPServer.new("127.0.0.1", relay_port)

      begin
        expect { described_class.start! }.not_to raise_error
        expect(described_class.relay_address).to eq("127.0.0.1:#{relay_port}")
      ensure
        external_hold.close
      end
    end
  end

  describe ".relay_address=" do
    it "injects a stub address without starting a server" do
      described_class.stop!
      described_class.relay_address = "10.0.0.1:9283"
      expect(described_class.relay_address).to eq("10.0.0.1:9283")
      described_class.relay_address = nil
    end
  end

  describe ".stop!" do
    it "clears relay_address" do
      described_class.stop!
      expect(described_class.relay_address).to be_nil
    end
  end

  describe "HTTP routes" do
    before do
      chat_session.update_columns(coding_relay_token: token)
      chat_session.chat_attachments.find_or_create_by!(attachable: repository)

      allow(ChatWorkspace).to receive(:file_tree).and_return({
        files: ["README.md", "app/main.rb"],
        checkout_branch: "syrus-chat-#{chat_session.id}"
      })
      allow(ChatWorkspace).to receive(:file_content).and_return({
        content: "# Widgets",
        binary: false,
        too_large: false
      })
      allow(ChatWorkspace).to receive(:file_bytes_result).and_return(
        ChatWorkspace::FileBytesResult.new(status: :ok, bytes: "preview".b)
      )
      allow(ChatWorkspace).to receive(:coding_diff).and_return("--- a/README.md\n+++ b/README.md")
      allow(ChatWorkspace).to receive(:coding_commits).and_return({
        commits: [
          { sha: "a" * 40, date: "2026-07-30 12:00:00 +0000", message: "Add widgets" }
        ]
      })
    end

    describe "non-GET request" do
      it "returns 405 for a POST request" do
        uri = URI("http://127.0.0.1:#{relay_port}/workspace/files?session_id=#{chat_session.id}")
        req = Net::HTTP::Post.new(uri)
        req["Authorization"] = "Bearer #{token}"
        res = VCR.turned_off { Net::HTTP.start(uri.host, uri.port) { |http| http.request(req) } }
        expect(res.code).to eq("405")
      end
    end

    describe "GET /workspace/files" do
      it "returns 422 when the session has no attached repository" do
        session_no_repo = ChatSession.create!(user: user)
        session_no_repo.update_columns(coding_relay_token: token)

        res = get_relay("/workspace/files?session_id=#{session_no_repo.id}")
        expect(res.code).to eq("422")
      end

      it "returns file list and checkout_branch for an authenticated session" do
        res = get_relay("/workspace/files?session_id=#{chat_session.id}")

        expect(res.code).to eq("200")
        body = JSON.parse(res.body)
        expect(body["files"]).to include("README.md")
        expect(body["checkout_branch"]).to eq("syrus-chat-#{chat_session.id}")
      end

      it "passes an optional ref to ChatWorkspace.file_tree" do
        sha = "d" * 40
        allow(ChatWorkspace).to receive(:file_tree).with(chat_session, repository, hash_including(ref: sha))
          .and_return(files: [ "historical.rb" ])

        res = get_relay("/workspace/files?session_id=#{chat_session.id}&ref=#{sha}")

        expect(res.code).to eq("200")
        expect(JSON.parse(res.body).fetch("files")).to include("historical.rb")
      end

      it "returns 401 for a wrong bearer token" do
        res = get_relay("/workspace/files?session_id=#{chat_session.id}", bearer: "wrong")
        expect(res.code).to eq("401")
      end

      it "returns 401 when Authorization header is absent" do
        res = get_relay("/workspace/files?session_id=#{chat_session.id}", bearer: nil)
        expect(res.code).to eq("401")
      end

      it "returns 404 for an unknown session_id" do
        res = get_relay("/workspace/files?session_id=999999", bearer: "irrelevant")
        expect(res.code).to eq("404")
      end

      it "returns 400 when session_id is omitted" do
        res = get_relay("/workspace/files")
        expect(res.code).to eq("400")
      end
    end

    describe "GET /workspace/file" do
      it "returns file content with the path merged in" do
        res = get_relay("/workspace/file?session_id=#{chat_session.id}&path=README.md")

        expect(res.code).to eq("200")
        body = JSON.parse(res.body)
        expect(body["content"]).to eq("# Widgets")
        expect(body["binary"]).to eq(false)
        expect(body["path"]).to eq("README.md")
      end

      it "returns 404 when ChatWorkspace.file_content returns nil (path traversal or missing file)" do
        allow(ChatWorkspace).to receive(:file_content).and_return(nil)

        res = get_relay("/workspace/file?session_id=#{chat_session.id}&path=../../../etc/passwd")
        expect(res.code).to eq("404")
      end

      it "returns 422 when path parameter is blank" do
        res = get_relay("/workspace/file?session_id=#{chat_session.id}&path=")
        expect(res.code).to eq("422")
      end

      it "returns 401 for a wrong bearer token" do
        res = get_relay("/workspace/file?session_id=#{chat_session.id}&path=README.md", bearer: "bad")
        expect(res.code).to eq("401")
      end

      it "passes an optional ref to ChatWorkspace.file_content" do
        sha = "b" * 40
        allow(ChatWorkspace).to receive(:file_content).with(chat_session, repository, "README.md", hash_including(ref: sha))
          .and_return(content: "Historical README")

        res = get_relay("/workspace/file?session_id=#{chat_session.id}&path=README.md&ref=#{sha}")

        expect(res.code).to eq("200")
        expect(JSON.parse(res.body).fetch("content")).to eq("Historical README")
      end

      it "reads from a specifically attached repository when requested" do
        workspace_repository = Factories.repository(user: user)
        chat_session.chat_attachments.find_or_create_by!(attachable: workspace_repository)
        allow(ChatWorkspace).to receive(:file_content).with(chat_session, repository, "SOUL.md", hash_including(ref: nil))
          .and_return(content: "Attached repository")

        res = get_relay("/workspace/file?session_id=#{chat_session.id}&path=SOUL.md&repository_id=#{repository.id}")

        expect(res.code).to eq("200")
        expect(JSON.parse(res.body).fetch("content")).to eq("Attached repository")
      end

      it "rejects a repository that is not attached to the chat" do
        unattached = Factories.repository(user: user)

        res = get_relay("/workspace/file?session_id=#{chat_session.id}&path=SOUL.md&repository_id=#{unattached.id}")

        expect(res.code).to eq("422")
      end
    end

    describe "GET /workspace/file-preview" do
      it "returns encoded bytes from the authenticated workspace read" do
        res = get_relay("/workspace/file-preview?session_id=#{chat_session.id}&path=logo.png")

        expect(res.code).to eq("200")
        expect(JSON.parse(res.body)["content_base64"]).to eq(Base64.strict_encode64("preview"))
      end

      it "preserves forbidden and oversized results" do
        allow(ChatWorkspace).to receive(:file_bytes_result).and_return(
          ChatWorkspace::FileBytesResult.new(status: :forbidden, bytes: nil),
          ChatWorkspace::FileBytesResult.new(status: :too_large, bytes: nil)
        )

        forbidden = get_relay("/workspace/file-preview?session_id=#{chat_session.id}&path=secret.png")
        too_large = get_relay("/workspace/file-preview?session_id=#{chat_session.id}&path=large.png")

        expect(forbidden.code).to eq("403")
        expect(too_large.code).to eq("413")
      end
    end

    describe "GET /workspace/html-preview" do
      def bundle(status, files: {})
        ChatWorkspace::PreviewBundleResult.new(status: status, root: "site", entry: "index.html", revision: "abc", files: files, skipped: [], truncated: false)
      end

      it "returns the jailed bundle base64-encoded, forwarding the selected ref" do
        allow(ChatWorkspace).to receive(:html_preview_bundle).and_call_original
        allow(ChatWorkspace).to receive(:html_preview_bundle)
          .with(chat_session, anything, "site/index.html", hash_including(ref: "a" * 40))
          .and_return(bundle(:ok, files: { "index.html" => "<p>hi</p>".b }))

        res = get_relay("/workspace/html-preview?session_id=#{chat_session.id}&path=site/index.html&ref=#{'a' * 40}")

        expect(res.code).to eq("200")
        body = JSON.parse(res.body)
        expect(body).to include("root" => "site", "entry" => "index.html", "revision" => "abc", "truncated" => false)
        expect(Base64.strict_decode64(body["files"]["index.html"])).to eq("<p>hi</p>")
      end

      it "maps bundle failures to statuses and requires a path and the bearer token" do
        allow(ChatWorkspace).to receive(:html_preview_bundle).and_return(bundle(:forbidden), bundle(:too_large), bundle(:unsupported), bundle(:not_found))

        codes = 4.times.map { get_relay("/workspace/html-preview?session_id=#{chat_session.id}&path=a.html").code }

        expect(codes).to eq(%w[403 413 415 404])
        expect(get_relay("/workspace/html-preview?session_id=#{chat_session.id}").code).to eq("422")
      end
    end

    describe "GET /workspace/commits" do
      it "returns recent commits for an authenticated session" do
        res = get_relay("/workspace/commits?session_id=#{chat_session.id}")

        expect(res.code).to eq("200")
        body = JSON.parse(res.body)
        expect(body.dig("commits", 0, "sha")).to eq("a" * 40)
        expect(body.dig("commits", 0, "message")).to eq("Add widgets")
      end
    end

    describe "GET /workspace/diff" do
      it "returns diff, mode, and checkout_branch" do
        res = get_relay("/workspace/diff?session_id=#{chat_session.id}&mode=cumulative")

        expect(res.code).to eq("200")
        body = JSON.parse(res.body)
        expect(body["diff"]).to include("README.md")
        expect(body["mode"]).to eq("cumulative")
        expect(body["checkout_branch"]).to eq(chat_session.coding_checkout_branch)
      end

      it "accepts mode=turn" do
        allow(ChatWorkspace).to receive(:coding_diff).with(chat_session, repository, hash_including(mode: :turn, ref: nil))
          .and_return("turn changes")

        res = get_relay("/workspace/diff?session_id=#{chat_session.id}&mode=turn")

        expect(res.code).to eq("200")
        expect(JSON.parse(res.body)["mode"]).to eq("turn")
        expect(JSON.parse(res.body).fetch("diff")).to eq("turn changes")
      end

      it "defaults to cumulative for an unrecognized mode value" do
        res = get_relay("/workspace/diff?session_id=#{chat_session.id}&mode=bogus")

        expect(res.code).to eq("200")
        expect(JSON.parse(res.body)["mode"]).to eq("cumulative")
      end

      it "returns 401 for a wrong bearer token" do
        res = get_relay("/workspace/diff?session_id=#{chat_session.id}&mode=cumulative", bearer: "bad")
        expect(res.code).to eq("401")
      end

      it "passes an optional ref to ChatWorkspace.coding_diff" do
        sha = "c" * 40
        allow(ChatWorkspace).to receive(:coding_diff).with(chat_session, repository, hash_including(mode: :cumulative, ref: sha))
          .and_return("historical changes")

        res = get_relay("/workspace/diff?session_id=#{chat_session.id}&ref=#{sha}")

        expect(res.code).to eq("200")
        expect(JSON.parse(res.body).fetch("diff")).to eq("historical changes")
      end
    end
  end
end
