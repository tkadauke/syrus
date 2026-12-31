require "rails_helper"
require_relative "../../support/walkthrough_helpers"

RSpec.describe VideoWalkthroughs::AnalyzeWalkthroughSegmentTool do
  include WalkthroughHelpers

  let(:user) { Factories.user(gemini_api_key: "gk-test") }
  let(:chat_session) { ChatSession.create!(user: user) }
  let(:findings) { { "findings" => "The banner reads: Save failed (E_TIMEOUT)." } }

  before do
    stub_analysis(findings)
    stub_video_upload("reup")
  end

  def create_walkthrough(**attrs)
    stored_walkthrough(
      chat_session: chat_session, state: "analyzed", analysis: { "summary" => "s" },
      gemini_file_uri: "https://generativelanguage.googleapis.com/v1beta/files/orig",
      gemini_file_active_at: Time.current, **attrs
    )
  end

  def window(body)
    video_part(body).fetch("video_metadata")
  end

  def server
    MCP::Server.new(name: "syrus-chat-sidecar", tools: [ described_class ], server_context: { chat_session: chat_session })
  end

  def call_tool(arguments)
    raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "analyze_walkthrough_segment", arguments: arguments } }.to_json)
    JSON.parse(raw, symbolize_names: true)
  end

  def payload(response)
    JSON.parse(response.fetch(:result).fetch(:content).first.fetch(:text), symbolize_names: true)
  end

  describe "happy path (retained file, fresh)" do
    it "re-analyzes the range against the retained file and returns the fine detail" do
      walkthrough = create_walkthrough

      response = call_tool(walkthrough_id: walkthrough.id, start: "01:12", end: "01:30", focus: "the exact error text")

      expect(response[:result][:isError]).to be_falsey
      body = payload(response)
      expect(body[:walkthrough_id]).to eq(walkthrough.id)
      expect(body[:range]).to eq("1:12–1:30")
      expect(body[:analysis]).to eq(findings.symbolize_keys)
      expect(WebMock).not_to have_requested(:post, upload_url)
      expect(resolutions).to eq([ "default" ])
      expect(video_part(generations.first)).to include(
        "file_data" => a_hash_including("file_uri" => walkthrough.gemini_file_uri, "mime_type" => "video/webm"),
        "video_metadata" => a_hash_including("start_offset" => "72s", "end_offset" => "90s")
      )
      expect(parts(generations.first)).to include(a_hash_including("text" => include("the exact error text")))
    end

    it "sends the mime of the UPLOADED file on the retained path, not the drifted post-transcode content_type" do
      # After the initial analysis transcodes the stored blob to mp4, the row's
      # content_type drifts to video/mp4 while the RETAINED Gemini upload is
      # still the pre-transcode webm. The retained-file zoom must reference the
      # uploaded mime (recorded in gemini_file_content_type), not content_type.
      walkthrough = create_walkthrough(content_type: "video/mp4", gemini_file_content_type: "video/webm")

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:10", end: "00:40", focus: "the exact error text")

      expect(response[:result][:isError]).to be_falsey
      expect(WebMock).not_to have_requested(:post, upload_url)
      expect(video_part(generations.first).fetch("file_data")).to include(
        "file_uri" => walkthrough.gemini_file_uri, "mime_type" => "video/webm"
      )
    end
  end

  describe "clamping" do
    it "caps end at the video duration" do
      walkthrough = create_walkthrough(duration_seconds: 95)

      call_tool(walkthrough_id: walkthrough.id, start: "01:00", end: "05:00", focus: "clicks")

      expect(window(generations.first)).to include("start_offset" => "60s", "end_offset" => "95s")
    end

    it "caps an over-long window to the segment length limit and notes the truncation" do
      # A full-res re-analysis of a huge window blows the free-tier per-minute
      # token budget; the tool clamps the clip to MAX_SEGMENT_SECONDS (4 min).
      walkthrough = create_walkthrough(duration_seconds: 15 * 60)

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:00", end: "15:00", focus: "everything")

      expect(response[:result][:isError]).to be_falsey
      expect(window(generations.first)).to include("start_offset" => "0s", "end_offset" => "240s")

      body = payload(response)
      expect(body[:range]).to eq("0:00–4:00")
      expect(body[:note]).to include("truncated")
      expect(body[:note]).to include("4-minute")
    end

    it "leaves a within-limit window untouched (no truncation note)" do
      walkthrough = create_walkthrough(duration_seconds: 15 * 60)

      response = call_tool(walkthrough_id: walkthrough.id, start: "01:00", end: "03:00", focus: "clicks")

      expect(window(generations.first)).to include("start_offset" => "60s", "end_offset" => "180s")
      expect(payload(response)).not_to have_key(:note)
    end

    it "rejects an empty or inverted window" do
      walkthrough = create_walkthrough

      response = call_tool(walkthrough_id: walkthrough.id, start: "01:30", end: "01:00", focus: "clicks")

      expect(response[:result][:isError]).to be(true)
      expect(response[:result][:content].first[:text]).to include("end must be after start")
      expect(generations).to be_empty
    end

    it "rejects unparseable timestamps" do
      walkthrough = create_walkthrough

      response = call_tool(walkthrough_id: walkthrough.id, start: "banana", end: "01:00", focus: "clicks")

      expect(response[:result][:isError]).to be(true)
      expect(response[:result][:content].first[:text]).to include("mm:ss or whole seconds")
    end
  end

  describe "expired / missing file handling" do
    it "re-uploads the stored blob when the retained file is past retention" do
      walkthrough = create_walkthrough(gemini_file_active_at: 3.days.ago)

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:10", end: "00:40", focus: "the sequence of clicks")

      expect(response[:result][:isError]).to be_falsey
      expect(WebMock).to have_requested(:post, upload_url).with(headers: { "X-Goog-Upload-Header-Content-Type" => "video/webm" })
      expect(WebMock).to have_requested(:post, "#{upload_url}?upload_id=test").with(body: "webm-bytes")
      # The tool persists the fresh upload and analyzes against it.
      expect(walkthrough.reload.gemini_file_uri).to eq("https://generativelanguage.googleapis.com/v1beta/files/reup")
      expect(video_part(generations.first).dig("file_data", "file_uri")).to eq("https://generativelanguage.googleapis.com/v1beta/files/reup")
    end

    it "re-uploads with the STORED BLOB's content_type, not the row's drifted content_type" do
      # Post-transcode the row's content_type is video/mp4, but here the stored
      # blob is a webm (drift / a not-yet-transcoded original). The re-upload
      # must describe the bytes it actually sends — the blob's content_type.
      walkthrough = create_walkthrough(gemini_file_active_at: 3.days.ago, content_type: "video/mp4")

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:10", end: "00:40", focus: "clicks")

      expect(response[:result][:isError]).to be_falsey
      expect(WebMock).to have_requested(:post, upload_url).with(headers: { "X-Goog-Upload-Header-Content-Type" => "video/webm" })
      expect(video_part(generations.first).dig("file_data", "mime_type")).to eq("video/webm")
      # The re-uploaded mime is stamped for any later retained-file pass.
      expect(walkthrough.reload.gemini_file_content_type).to eq("video/webm")
    end

    it "returns a clean tool error when the stored blob cannot be read (pruned/unreadable)" do
      walkthrough = create_walkthrough(gemini_file_active_at: 3.days.ago)
      # Delete the physical file but keep the attachment + blob rows: file is
      # still 'attached' and blob.content_type is readable, but download raises —
      # exactly the ActiveStorage failure that used to escape the rescues.
      walkthrough.file.blob.service.delete(walkthrough.file.blob.key)

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:10", end: "00:40", focus: "clicks")

      expect(response[:result][:isError]).to be(true)
      expect(response[:result][:content].first[:text]).to include("Could not read the stored video")
      expect(WebMock).not_to have_requested(:post, upload_url)
      expect(generations).to be_empty
    end

    it "reports the video expired when past retention and the blob is gone (unattached)" do
      walkthrough = create_walkthrough(gemini_file_active_at: 3.days.ago)
      walkthrough.file.purge

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:10", end: "00:40", focus: "clicks")

      expect(response[:result][:isError]).to be(true)
      expect(response[:result][:content].first[:text]).to include("expired")
      expect(generations).to be_empty
    end
  end

  describe "scoping + state guards" do
    it "does not find a walkthrough from another chat" do
      other = ChatSession.create!(user: user)
      walkthrough = create_walkthrough(chat_session: other)

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:10", end: "00:40", focus: "clicks")

      expect(response[:result][:isError]).to be(true)
      expect(response[:result][:content].first[:text]).to include("not found in this chat")
    end

    it "rejects a walkthrough with no completed analysis" do
      walkthrough = create_walkthrough(state: "uploaded", analysis: nil)

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:10", end: "00:40", focus: "clicks")

      expect(response[:result][:isError]).to be(true)
      expect(response[:result][:content].first[:text]).to include("no completed analysis")
    end

    it "maps Gemini rate limiting to a retry-friendly tool error" do
      stub_analysis(findings, quota: :always)
      walkthrough = create_walkthrough

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:10", end: "00:40", focus: "clicks")

      expect(response[:result][:isError]).to be(true)
      expect(response[:result][:content].first[:text]).to include("quota")
    end
  end

  # Graceful degradation mirroring the whole-video analysis job: a full-res
  # segment that blows the free-tier per-minute token window retries ONCE at
  # low resolution before surfacing the quota error. Full res stays the default
  # (LOW garbles small text — the whole point of the zoom).
  describe "rate-limit low-resolution fallback" do
    it "retries the segment once at low resolution when the full-res pass is rate-limited" do
      stub_analysis({ "findings" => "low-res answer" }, quota: :full)
      walkthrough = create_walkthrough

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:10", end: "00:40", focus: "clicks")

      expect(response[:result][:isError]).to be_falsey
      expect(resolutions).to eq(%w[default MEDIA_RESOLUTION_LOW])
      expect(generations.map { |body| window(body) }).to all(include("start_offset" => "10s", "end_offset" => "40s"))
      expect(payload(response)[:analysis]).to eq(findings: "low-res answer")
    end

    it "surfaces the quota error only after the low-res retry also rate-limits" do
      stub_analysis(findings, quota: :always)
      walkthrough = create_walkthrough

      response = call_tool(walkthrough_id: walkthrough.id, start: "00:10", end: "00:40", focus: "clicks")

      expect(response[:result][:isError]).to be(true)
      expect(response[:result][:content].first[:text]).to include("quota")
      expect(resolutions).to eq(%w[default MEDIA_RESOLUTION_LOW])
    end
  end

  describe "registration" do
    # The tool moved out of core's McpToolRegistry when the plugin was
    # extracted, so what it now has to prove is that the plugin's tool set
    # advertises it -- and only at the deferred tier, since a chat with no
    # walkthrough in it should not spend prompt budget on the schema.
    it "is advertised by the plugin's chat tool set at the deferred tier only" do
      names = VideoWalkthroughs::ChatToolSet.tool_definitions(tier: :deferred).map { |tool| tool[:name] }

      expect(names).to include("analyze_walkthrough_segment")
      expect(VideoWalkthroughs::ChatToolSet.available_for?(nil, tier: :deferred)).to be true
      expect(VideoWalkthroughs::ChatToolSet.available_for?(nil, tier: :essential)).to be false
    end
  end
end
