require "rails_helper"

RSpec.describe SyrusBrowser::ArtifactSinks do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let(:png_bytes) { "\x89PNG\r\n\x1a\n".b }

  describe SyrusBrowser::ArtifactSinks::VisualReviewDraft do
    let_it_be(:run) { Factories.job(repository: repository, user: user).initial_run }
    let(:workflow) { run.workflow }
    let(:step) { run.step }

    it "persists sanitized, deduplicated run-scoped draft evidence" do
      sink = described_class.new(run)
      metadata = { "page" => { "url" => "http://user:pass@127.0.0.1/orders?token=secret#access_token=hidden", "title" => "Orders token=secret" },
                   "viewport" => { "width" => 390, "height" => 844, "token" => "secret" },
                   "device" => "iphone-15-pro", "subject" => { "ref" => "token=secret" } }
      first = sink.capture(bytes: png_bytes, content_type: "image/png", title: "browser_screenshot capture", metadata: metadata)
      second = sink.capture(bytes: png_bytes, content_type: "image/png", title: "browser_screenshot capture", metadata: metadata)

      expect(second).to eq(first)
      expect(first).to have_attributes(status: "draft", sequence: 1, run: run, step: step, device: "iphone-15-pro")
      expect(first.page_identity).to include("url" => "/orders", "title" => "Orders token=[REDACTED]")
      expect(first.viewport).to eq("width" => 390, "height" => 844)
      expect(first.subject).to eq("ref" => "token=[REDACTED]")
      expect(first.attributes.to_json).not_to include("secret", "pass", "access_token")
      expect(first.image.download).to eq(png_bytes)
    end

    # Regression: the evidence row was committed before its image upload, so
    # a storage outage left evidence whose image file never arrived.
    it "records no evidence when the image upload fails" do
      allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(Errno::ETIMEDOUT, "minio:9000")

      expect {
        described_class.new(run).capture(bytes: png_bytes, content_type: "image/png", title: "browser_screenshot capture")
      }.to raise_error(Errno::ETIMEDOUT)

      expect(workflow.visual_evidences.reload).to be_empty
      expect(ActiveStorage::Attachment.where(record_type: "WorkflowVisualEvidence")).to be_empty
    end

    it "serializes sequence allocation on the source run" do
      sink = described_class.new(run)

      expect(run).to receive(:with_lock).and_call_original
      evidence = sink.capture(bytes: png_bytes, content_type: "image/png", title: "browser_screenshot capture")

      expect(evidence.sequence).to eq(1)
    end

    it "does not persist snapshot image blocks" do
      result = described_class.new(run).capture(bytes: png_bytes, content_type: "image/png", title: "browser_snapshot capture")
      expect(result).to be_nil
      expect(workflow.visual_evidences).to be_empty
    end
  end

  describe SyrusBrowser::ArtifactSinks::Null do
    it "does nothing and returns nil" do
      expect(described_class.new.capture(bytes: png_bytes, content_type: "image/png", title: "x")).to be_nil
    end

    it "never touches ChatMediaLibrary" do
      expect { described_class.new.capture(bytes: png_bytes, content_type: "image/png", title: "x") }.not_to change(Document, :count)
    end
  end

  describe SyrusBrowser::ArtifactSinks::ChatMedia do
    it "materializes a chat media Document via ChatMediaLibrary" do
      sink = described_class.new(chat_session)

      document = sink.capture(bytes: png_bytes, content_type: "image/png", title: "browser_screenshot capture")

      expect(chat_session.chat_attachments.where(attachable: document)).to exist
      expect(document).to have_attributes(title: "browser_screenshot capture", content_type: "image/png")
      expect(document.file.download).to eq(png_bytes)
    end

    it "actually creates the Document + ChatAttachment end to end" do
      sink = described_class.new(chat_session)

      document = sink.capture(bytes: png_bytes, content_type: "image/png", title: "Screenshot")

      expect(document).to be_a(Document)
      expect(chat_session.chat_attachments.reload.map(&:attachable)).to include(document)
    end

    it "is a no-op when there is no chat session (defensive fallback)" do
      sink = described_class.new(nil)

      expect { expect(sink.capture(bytes: png_bytes, content_type: "image/png", title: "x")).to be_nil }.not_to change(Document, :count)
    end

    it "stamps the runtime session's latest_frame_url/at when given a runtime_session" do
      repository_for_session = repository
      runtime_session = RuntimeSession.create!(repository: repository_for_session, chat_session: chat_session, workspace_ref: "a", provider_key: "browser", display_name: "Browser", state: "running")
      sink = described_class.new(chat_session, runtime_session: runtime_session)

      document = sink.capture(bytes: png_bytes, content_type: "image/png", title: "Screenshot")

      runtime_session.reload
      expect(runtime_session.latest_frame_url).to eq("/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{runtime_session.id}/frame")
      expect(runtime_session.latest_frame_at).to be_present
      expect(runtime_session.metadata["latest_frame_document_id"]).to eq(document.id)
    end

    it "does not touch any runtime session when none is given" do
      sink = described_class.new(chat_session)

      expect { sink.capture(bytes: png_bytes, content_type: "image/png", title: "x") }.not_to raise_error
    end

    it "surfaces a captured Runtime Session screenshot through the core list_chat_media MCP tool as a chat_image, with no dedicated media source needed" do
      runtime_session = RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "browser", display_name: "Browser", state: "running")
      sink = described_class.new(chat_session, runtime_session: runtime_session)
      document = sink.capture(bytes: png_bytes, content_type: "image/png", title: "Runtime capture")

      server = MCP::Server.new(
        name: "syrus-chat-sidecar",
        tools: [ Mcp::Tools::ListChatMediaTool ],
        server_context: { chat_session: chat_session }
      )
      raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "list_chat_media", arguments: {} } }.to_json)
      result = JSON.parse(raw, symbolize_names: true)
      payload = JSON.parse(result.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)

      expect(payload[:chat_images]).to contain_exactly(
        include(id: "chat_image:#{document.id}", kind: "chat_image", filename: document.filename, content_type: "image/png")
      )
    end
  end
end
