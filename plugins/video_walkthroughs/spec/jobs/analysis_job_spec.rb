require "rails_helper"
require_relative "../support/walkthrough_helpers"

RSpec.describe VideoWalkthroughs::AnalysisJob do
  include WalkthroughHelpers

  before do
    PluginRecord.find_or_create_by!(name: "video_walkthroughs").update!(enabled: true, disableable: true)
  end

  include ActiveJob::TestHelper

  let(:user) { Factories.user(gemini_api_key: "gk-test") }
  let(:chat) { ChatSession.create!(user: user) }

  let(:analysis) do
    {
      "summary" => "The checkout flow mostly works, but saving settings fails silently.",
      "transcript" => [
        { "timestamp" => "00:05", "text" => "Adding a widget to the cart." },
        { "timestamp" => "01:12", "text" => "Clicking save, and nothing happens." }
      ],
      "sections" => [
        { "start" => "00:00", "end" => "01:00", "title" => "Checkout", "summary" => "Buys a widget." },
        { "start" => "01:00", "end" => "01:35", "title" => "Settings", "summary" => "Tries to save preferences." }
      ],
      "issues" => [
        {
          "title" => "Save button does nothing",
          "severity" => "high",
          "surface" => "settings",
          "timestamp" => "01:12",
          "description" => "Clicking Save shows no feedback and persists nothing.",
          "transcript_evidence" => "Clicking save, and nothing happens.",
          "visual_evidence" => "no toast, no spinner appears",
          "user_flagged" => true,
          "needs_closer_look" => false
        }
      ],
      "open_questions" => [ "Should drafts autosave?" ]
    }
  end

  around do |example|
    original = VideoWalkthroughs::Gemini::VideoTranscoder.runner
    VideoWalkthroughs::Gemini::VideoTranscoder.runner = ->(_cmd) { [ "", 1 ] }
    example.run
  ensure
    VideoWalkthroughs::Gemini::VideoTranscoder.runner = original
  end

  before do
    allow(AppEvents).to receive(:broadcast).and_call_original
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    stub_video_upload("fake-123")
    stub_analysis(analysis)
  end

  def create_walkthrough(**attrs)
    stored_walkthrough(chat_session: chat, **attrs)
  end

  describe "happy path" do
    it "analyzes the video, persists the analysis, and injects the queued chat turn" do
      walkthrough = create_walkthrough(note: "Watch the save button")

      described_class.perform_now(walkthrough.id)

      walkthrough.reload
      expect(walkthrough).to be_analyzed
      expect(walkthrough.analysis).to eq(analysis)
      expect(walkthrough.gemini_file_uri).to eq("https://generativelanguage.googleapis.com/v1beta/files/fake-123")
      expect(walkthrough.gemini_file_active_at).to be_present
      # The mime of the bytes UPLOADED is recorded so the segment "zoom in" path
      # can re-reference the retained file with the right mimeType.
      expect(walkthrough.gemini_file_content_type).to eq("video/webm")
      expect(walkthrough.analyzed_at).to be_present
      expect(walkthrough.error_message).to be_nil

      expect(WebMock).to have_requested(:post, upload_url).with(
        headers: { "X-Goog-Upload-Header-Content-Length" => "10", "X-Goog-Upload-Header-Content-Type" => "video/webm" },
        body: hash_including("file" => hash_including("display_name" => "Checkout run"))
      )
      expect(WebMock).to have_requested(:post, "#{upload_url}?upload_id=test").with(body: "webm-bytes")
      expect(resolutions).to eq([ "default" ])
      expect(video_part(generations.first).fetch("file_data")).to include(
        "file_uri" => walkthrough.gemini_file_uri, "mime_type" => "video/webm"
      )

      queued = chat.chat_queued_messages.order(:id).last
      expect(queued).to be_present
      # The message is the VIDEO + the operator's note — NOT the analysis, which
      # the agent pulls itself via get_walkthrough_analysis. It must never read as
      # a wall of user-typed text.
      expect(queued.text).to eq("Watch the save button")
      expect(queued.content["video_walkthrough_id"]).to eq(walkthrough.id)
      expect(queued.content["source"]).to eq("walkthrough")
      expect(queued.text).not_to include("## Sections")
      expect(queued.text).not_to include("## Narration transcript")
    end

    it "promotes the queued message into a ChatMessage and enqueues a ChatTurnJob when the chat is idle" do
      # A chat with no messages, no in-flight turn, no running agent process,
      # and no stop request is idle per ChatQueuedMessagePromoter, so the
      # injected turn is delivered immediately.
      walkthrough = create_walkthrough

      described_class.perform_now(walkthrough.id)

      queued = chat.chat_queued_messages.order(:id).last
      expect(queued.delivered_at).to be_present

      message = chat.messages.where(role: "user").sole
      expect(message.content).to include("text" => queued.text, "video_walkthrough_id" => walkthrough.id)
      expect(ChatTurnJob).to have_been_enqueued.with(chat.id, message.id).once
    end

    it "broadcasts analyzing and analyzed state changes" do
      walkthrough = create_walkthrough

      described_class.perform_now(walkthrough.id)

      expect(AppEvents).to have_received(:broadcast).with(
        hash_including(user: user, type: "video_walkthrough.analyzing", resource: "video_walkthrough", id: walkthrough.id)
      )
      expect(AppEvents).to have_received(:broadcast).with(
        hash_including(user: user, type: "video_walkthrough.analyzed", resource: "video_walkthrough", id: walkthrough.id)
      )
    end
  end

  describe "user without a Gemini key" do
    it "fails with a not-configured message without contacting Gemini" do
      keyless = Factories.user
      keyless_chat = ChatSession.create!(user: keyless)
      walkthrough = create_walkthrough(chat_session: keyless_chat, user: keyless)

      described_class.perform_now(walkthrough.id)

      walkthrough.reload
      expect(walkthrough).to be_failed
      expect(walkthrough.error_message).to include("not configured")
      expect(WebMock).not_to have_requested(:any, %r{https://generativelanguage\.googleapis\.com/})
      expect(AppEvents).to have_received(:broadcast).with(
        hash_including(type: "video_walkthrough.failed", id: walkthrough.id)
      )
      expect(keyless_chat.chat_queued_messages).to be_empty
    end
  end

  describe "Gemini errors" do
    context "auth error" do
      before { stub_request(:post, upload_url).to_return_json(status: 403, body: { error: { message: "API key not valid." } }) }

      it "fails and points at the key" do
        walkthrough = create_walkthrough

        described_class.perform_now(walkthrough.id)

        walkthrough.reload
        expect(walkthrough).to be_failed
        expect(walkthrough.error_message).to include("Gemini rejected the API key")
        expect(walkthrough.error_message).to include("API key not valid.")
        expect(walkthrough.error_message).to include("Credentials")
        expect(AppEvents).to have_received(:broadcast).with(
          hash_including(type: "video_walkthrough.failed", id: walkthrough.id)
        )
      end
    end

    context "rate limited" do
      before { stub_request(:post, upload_url).to_return_json(status: 429, body: { error: { message: "quota" } }) }

      it "fails with the quota message" do
        walkthrough = create_walkthrough

        described_class.perform_now(walkthrough.id)

        walkthrough.reload
        expect(walkthrough).to be_failed
        expect(walkthrough.error_message).to include("quota")
      end
    end

    context "generic client error" do
      let(:provider_message) { "fixture upload unavailable" }
      before { stub_request(:post, upload_url).to_return_json(status: 500, body: { error: { message: provider_message } }) }

      it "fails with the error text" do
        walkthrough = create_walkthrough

        described_class.perform_now(walkthrough.id)

        walkthrough.reload
        expect(walkthrough).to be_failed
        expect(walkthrough.error_message).to eq(provider_message)
      end
    end
  end

  describe "no-op guards" do
    it "returns without side effects when the walkthrough is already analyzed" do
      walkthrough = create_walkthrough(state: "analyzed")

      described_class.perform_now(walkthrough.id)

      expect(walkthrough.reload.state).to eq("analyzed")
      expect(WebMock).not_to have_requested(:any, %r{https://generativelanguage\.googleapis\.com/})
      expect(AppEvents).not_to have_received(:broadcast).with(hash_including(resource: "video_walkthrough", id: walkthrough.id))
      expect(chat.chat_queued_messages).to be_empty
    end

    it "fails the walkthrough terminally when the labs flag is off" do
      walkthrough = create_walkthrough(state: "uploaded")
      PluginRecord.find_by!(name: "video_walkthroughs").update!(enabled: false)

      described_class.perform_now(walkthrough.id)

      # Terminal state, not a silent return — the composer chip polls to a
      # resolution and must not spin forever.
      expect(walkthrough.reload.state).to eq("failed")
      expect(walkthrough.error_message).to include("not enabled")
      expect(WebMock).not_to have_requested(:any, %r{https://generativelanguage\.googleapis\.com/})
    end

    it "returns without raising for a missing walkthrough id" do
      missing_id = VideoWalkthroughs::Walkthrough.maximum(:id).to_i + 1

      expect { described_class.perform_now(missing_id) }.not_to raise_error
      expect(WebMock).not_to have_requested(:any, %r{https://generativelanguage\.googleapis\.com/})
      expect(AppEvents).not_to have_received(:broadcast).with(hash_including(resource: "video_walkthrough", id: missing_id))
    end
  end

  # Regression: a transport failure from Gemini used to escape the rescue
  # chain (only Net::* / specific Gemini errors were caught), leaving the
  # walkthrough stranded in "analyzing" with a forever-spinning chip. The
  # client now wraps transport failures as VideoWalkthroughs::Gemini::Client::ConnectionError and
  # the job rescues it into a terminal "failed" state.
  describe "transient network failure" do
    before { stub_request(:post, upload_url).to_raise(SocketError) }

    it "marks the walkthrough failed (never stuck analyzing) and broadcasts the failure" do
      walkthrough = create_walkthrough

      described_class.perform_now(walkthrough.id)

      walkthrough.reload
      expect(walkthrough).to be_failed
      expect(walkthrough.state).not_to eq("analyzing")
      expect(walkthrough.error_message).to include("Could not reach Gemini")
      expect(AppEvents).to have_received(:broadcast).with(
        hash_including(type: "video_walkthrough.failed", id: walkthrough.id)
      )
    end
  end

  # Regression: any unexpected exception class (not just the Gemini hierarchy)
  # must be caught by the StandardError catch-all so nothing can strand the
  # walkthrough in "analyzing". A bare RuntimeError used to propagate.
  describe "unexpected error via the StandardError catch-all" do
    before { stub_request(:post, upload_url).to_raise(RuntimeError.new("boom")) }

    it "marks the walkthrough failed instead of propagating" do
      walkthrough = create_walkthrough

      expect { described_class.perform_now(walkthrough.id) }.not_to raise_error

      walkthrough.reload
      expect(walkthrough).to be_failed
      expect(walkthrough.state).not_to eq("analyzing")
      expect(walkthrough.error_message).to include("unexpected error")
      expect(walkthrough.error_message).to include("RuntimeError")
    end
  end

  # Regression: a chat-delivery failure must not masquerade as analysis
  # success. Delivery runs BEFORE the "analyzed" broadcast/state: if it raises,
  # deliver_chat_turn marks the row failed with a "succeeded but posting"
  # message and the job returns without ever broadcasting "analyzed". Ordering
  # matters — an "analyzed" broadcast first would clear the frontend chip and
  # make the subsequent "failed" event a no-op, hiding the failure.
  describe "chat delivery failure" do
    it "ends failed with the posting message and never broadcasts analyzed, though the analysis persisted" do
      walkthrough = create_walkthrough
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue).and_call_original
      allow(ActiveJob::Base.queue_adapter).to receive(:enqueue).with(a_kind_of(ChatTurnJob)).and_raise("queue offline")

      described_class.perform_now(walkthrough.id)

      walkthrough.reload
      expect(walkthrough).to be_failed
      expect(walkthrough.error_message).to include("succeeded but posting")
      # Analysis is preserved so a retry skips Gemini and just re-delivers.
      expect(walkthrough.analysis).to eq(analysis)
      # The frontend only ever sees analyzing → failed, never analyzed-then-failed.
      expect(AppEvents).to have_received(:broadcast).with(
        hash_including(type: "video_walkthrough.analyzing", id: walkthrough.id)
      )
      expect(AppEvents).to have_received(:broadcast).with(
        hash_including(type: "video_walkthrough.failed", id: walkthrough.id)
      )
      expect(AppEvents).not_to have_received(:broadcast).with(
        hash_including(type: "video_walkthrough.analyzed", id: walkthrough.id)
      )
    end
  end

  # Regression / re-delivery path: a retried walkthrough whose analysis already
  # succeeded (the earlier failure was in chat delivery) must NOT re-hit Gemini
  # — the 48h Files-API retention makes re-analysis wasteful — but must still
  # inject the chat turn.
  describe "re-delivery path (analysis already present)" do
    it "skips Gemini entirely but still injects the queued chat turn" do
      walkthrough = create_walkthrough(analysis: analysis)

      described_class.perform_now(walkthrough.id)

      walkthrough.reload
      expect(walkthrough).to be_analyzed
      expect(WebMock).not_to have_requested(:any, %r{https://generativelanguage\.googleapis\.com/})

      queued = chat.chat_queued_messages.order(:id).last
      expect(queued).to be_present
      expect(queued.content["video_walkthrough_id"]).to eq(walkthrough.id)
      expect(queued.content["source"]).to eq("walkthrough")
      # Re-delivery still posts the video message, not the analysis text.
      expect(queued.text).not_to include("## Sections")
    end

    it "does not stack a duplicate queued message when one already exists (retry idempotency)" do
      walkthrough = create_walkthrough(analysis: analysis)
      chat.update!(turn_in_flight: true)
      described_class.perform_now(walkthrough.id)
      pending = chat.chat_queued_messages.pending.sole
      walkthrough.reload.update!(state: "uploaded")
      chat.update!(turn_in_flight: false)

      expect {
        described_class.perform_now(walkthrough.id)
      }.not_to change { chat.chat_queued_messages.count }
      expect(pending.reload.delivered_at).to be_present
    end
  end

  # Graceful degradation: a long video at full resolution can blow the
  # free-tier per-minute token window. The job retries ONCE at low resolution,
  # but only for videos at/beyond the fallback threshold — a short video that
  # gets rate-limited is a genuine transient blip and re-fails outright.
  describe "rate-limit graceful degradation" do
    context "short video (duration < threshold)" do
      before { stub_analysis(analysis, quota: :always) }

      it "fails with the quota message and never retries at low resolution" do
        short = (VideoWalkthroughs::Gemini::Client::LOW_RESOLUTION_FALLBACK_SECONDS - 1)
        walkthrough = create_walkthrough(duration_seconds: short)

        described_class.perform_now(walkthrough.id)

        walkthrough.reload
        expect(walkthrough).to be_failed
        expect(walkthrough.error_message).to include("quota")
        expect(resolutions).to eq([ "default" ])
      end
    end

    context "long video (duration >= threshold)" do
      before { stub_analysis(analysis, quota: :full) }

      it "retries at low resolution and succeeds" do
        long = VideoWalkthroughs::Gemini::Client::LOW_RESOLUTION_FALLBACK_SECONDS
        walkthrough = create_walkthrough(duration_seconds: long)

        described_class.perform_now(walkthrough.id)

        walkthrough.reload
        expect(walkthrough).to be_analyzed
        expect(walkthrough.analysis).to eq(analysis)
        expect(resolutions).to eq(%w[default MEDIA_RESOLUTION_LOW])
      end
    end
  end

  # Storage transcode: after analysis + screenshots, compact_for_storage
  # transcodes the crisp source to a compact 720p mp4 that REPLACES the stored
  # blob so the durable artifact is small. Best-effort — no ffmpeg keeps the
  # original webm; a working transcode swaps in the mp4.
  describe "storage transcode (compact_for_storage)" do
    def transcode_with(&encode)
      VideoWalkthroughs::Gemini::VideoTranscoder.runner = lambda do |cmd|
        next [ "", 0 ] if cmd.include?("-version")

        encode.call(cmd)
      end
    end

    it "keeps the original webm blob when ffmpeg is unavailable" do
      VideoWalkthroughs::Gemini::VideoTranscoder.runner = lambda do |cmd|
        expect(cmd).to include("-version")
        [ "", 1 ]
      end
      walkthrough = create_walkthrough

      described_class.perform_now(walkthrough.id)

      walkthrough.reload
      expect(walkthrough).to be_analyzed
      expect(walkthrough.content_type).to eq("video/webm")
      expect(walkthrough.file.content_type).to eq("video/webm")
      expect(walkthrough.file.filename.to_s).to eq("walkthrough.webm")
    end

    it "replaces the stored blob with the compact mp4 and updates content_type + byte_size" do
      mp4_bytes = "fake-mp4-bytes-that-are-a-bit-longer-than-the-webm"
      transcode_with do |cmd|
        expect(File.binread(cmd.fetch(cmd.index("-i") + 1))).to eq("webm-bytes")
        File.binwrite(cmd.last, mp4_bytes)
        [ "", 0 ]
      end
      walkthrough = create_walkthrough

      described_class.perform_now(walkthrough.id)

      walkthrough.reload
      expect(walkthrough).to be_analyzed
      # The stored blob was swapped for the compact mp4.
      expect(walkthrough.content_type).to eq("video/mp4")
      # ...but the recorded UPLOAD mime stays the pre-transcode webm — that's
      # what the retained Gemini file actually is, so the segment zoom uses it.
      expect(walkthrough.gemini_file_content_type).to eq("video/webm")
      expect(walkthrough.byte_size).to eq(mp4_bytes.bytesize)
      expect(walkthrough.file.content_type).to eq("video/mp4")
      expect(walkthrough.file.filename.to_s).to eq("walkthrough.mp4")
      expect(walkthrough.file.download).to eq(mp4_bytes)
    end

    it "keeps the original blob when the transcode fails (returns false)" do
      transcode_with { [ "encode failed", 1 ] }
      walkthrough = create_walkthrough

      described_class.perform_now(walkthrough.id)

      walkthrough.reload
      expect(walkthrough).to be_analyzed
      expect(walkthrough.content_type).to eq("video/webm")
      expect(walkthrough.file.content_type).to eq("video/webm")
    end

    it "still ends analyzed (keeping the original) when the transcode raises" do
      # An exception from the availability probe escapes the transcoder's own rescue.
      VideoWalkthroughs::Gemini::VideoTranscoder.runner = ->(_cmd) { raise "ffmpeg blew up" }
      walkthrough = create_walkthrough

      expect { described_class.perform_now(walkthrough.id) }.not_to raise_error

      walkthrough.reload
      expect(walkthrough).to be_analyzed
      expect(walkthrough.error_message).to be_nil
      expect(walkthrough.content_type).to eq("video/webm")
    end

    it "purges the original blob after the swap so it is not orphaned" do
      # has_one_attached :file is dependent: :purge, which does NOT purge on
      # replace — the job must purge the old blob explicitly, or every
      # transcode leaks the crisp original (uncounted by the size budget).
      transcode_with do |cmd|
        File.binwrite(cmd.last, "compact-mp4-bytes")
        [ "", 0 ]
      end
      walkthrough = create_walkthrough
      original_blob = walkthrough.file.blob

      perform_enqueued_jobs(only: ActiveStorage::PurgeJob) do
        described_class.perform_now(walkthrough.id)
      end

      walkthrough.reload
      # Swapped to a new blob, and the original was purged — not left dangling.
      expect(walkthrough.file.blob.id).not_to eq(original_blob.id)
      expect(ActiveStorage::Blob.exists?(original_blob.id)).to be false
    end
  end

  describe "queue" do
    it "runs on the dedicated videos queue" do
      expect(described_class.new.queue_name).to eq("videos")
    end
  end

  # Regression: the note is read from the persisted column, not a job kwarg, and
  # becomes the video message's text (ChatTurnJob renders it into the agent's
  # orientation prompt).
  describe "note from the persisted column" do
    it "carries the persisted note as the video message's text" do
      walkthrough = create_walkthrough(note: "Focus on the flaky Save button")

      described_class.perform_now(walkthrough.id)

      queued = chat.chat_queued_messages.order(:id).last
      expect(queued.text).to eq("Focus on the flaky Save button")
      expect(queued.content["video_walkthrough_id"]).to eq(walkthrough.id)
    end
  end
end
