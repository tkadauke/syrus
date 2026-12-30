require "rails_helper"
require_relative "../../support/browser_mcp"

RSpec.describe SyrusBrowser::ScreenshotTool do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  include_context "browser MCP transport"
  let(:image_response) do
    { "result" => { "content" => [ { "type" => "image", "data" => "base64data", "mimeType" => "image/png" } ] } }
  end

  it "declares the browser_screenshot tool name" do
    expect(described_class.tool_name).to eq("browser_screenshot")
  end

  it "opts in to artifact capture" do
    expect(described_class.captures_artifact?).to be true
  end

  context "in a workflow Run without an evidence sink" do
    let(:run) { Factories.job_with_run.runs.sole }
    let(:ctx) { { run_id: run.id } }

    before do
      allow(client).to receive(:call_tool).and_return(image_response)
    end

    it "returns the image content unchanged (byte-for-byte) and does not persist anything" do
      response = nil
      expect { response = described_class.call(target: "e1", server_context: ctx) }.not_to change(Document, :count)
      expect(run.workflow.visual_evidences).to be_empty

      expect(response).not_to be_error
      expect(response.content).to eq([ { type: "image", data: "base64data", mimeType: "image/png" } ])
    end
  end

  context "in a Coding Mode chat's runtime session path" do
    let(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
    let(:runtime_session) do
      RuntimeSession.create!(
        repository: repository, chat_session: chat_session,
        workspace_ref: "/workspace", provider_key: "browser", display_name: "Browser", state: "running"
      )
    end

    before do
      runtime_session
      allow_any_instance_of(SyrusBrowser::RuntimeSessionProvider).to receive(:session_live?).and_return(true)
      allow(client).to receive(:call_tool).and_return(image_response)
    end

    it "still returns the image content to the caller" do
      response = described_class.call(target: "e1", server_context: { chat_session: chat_session })

      expect(response).not_to be_error
      expect(response.content).to eq([ { type: "image", data: "base64data", mimeType: "image/png" } ])
    end

    it "also files the screenshot as a chat-visible Document" do
      expect { described_class.call(target: "e1", server_context: { chat_session: chat_session }) }
        .to change { chat_session.chat_attachments.count }.by(1)

      document = chat_session.chat_attachments.reload.last.attachable
      expect(document).to be_a(Document)
      expect(document.content_type).to eq("image/png")
    end

    it "does not fail the tool call if capture fails" do
      allow(ActiveStorage::Blob.service).to receive(:upload).and_raise("token=secret")
      allow(Rails.logger).to receive(:warn).and_call_original

      response = described_class.call(target: "e1", server_context: { chat_session: chat_session })

      expect(response).not_to be_error
      expect(Rails.logger).to have_received(:warn).with(a_string_including("token=[REDACTED]")).at_least(:once)
      expect(Rails.logger).not_to have_received(:warn).with(a_string_including("token=secret"))
    end

    it "redacts metadata capture failures without failing the screenshot" do
      allow(client).to receive(:call_tool) do |name:, **|
        raise "token=secret" if name == "browser_evaluate"

        image_response
      end
      allow(Rails.logger).to receive(:warn).and_call_original

      response = described_class.call(target: "e1", server_context: { chat_session: chat_session })

      expect(response).not_to be_error
      expect(Rails.logger).to have_received(:warn).with(a_string_including("token=[REDACTED]")).at_least(:once)
      expect(Rails.logger).not_to have_received(:warn).with(a_string_including("token=secret"))
      expect(response.content.first[:type]).to eq("image")
    end
  end
end
