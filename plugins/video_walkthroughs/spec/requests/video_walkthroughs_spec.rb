require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")
require_relative "../support/walkthrough_helpers"

RSpec.describe "API: /api/v1/app video walkthroughs", type: :request do
  include WalkthroughHelpers

  let(:user) { Factories.user(gemini_api_key: "gk-test") }
  let(:chat) { ChatSession.create!(user: user) }

  it_behaves_like "a saved navigation destination", "video_walkthroughs" do
    let(:record) { create_walkthrough(chat:) }
    let(:provider_id) { "core.slugs" }
    let(:target_id) { "slug:WALKTHROUGH:#{record.id}" }
    let(:query) { "WALKTHROUGH-#{record.id}" }
    let(:canonical_url) { "/chats/#{chat.id}#walkthrough-#{record.id}" }
  end

  def parse_body
    JSON.parse(response.body)
  end

  def upload_file(name: "walkthrough.webm", content_type: "video/webm", content: "webm-bytes")
    file = Tempfile.new([ "walkthrough", File.extname(name) ])
    file.binmode
    file.write(content)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, content_type, original_filename: name)
  end

  def create_walkthrough(chat:, state: "uploaded", **attrs)
    stored_walkthrough(chat_session: chat, duration_seconds: 60, state: state, **attrs)
  end

  # The plugin is its own feature flag now: it ships default_enabled false, so
  # every example that expects the endpoints to exist has to turn it on.
  before { PluginRecord.find_or_create_by!(name: "video_walkthroughs").update!(enabled: true, disableable: true) }

  before { ActiveJob::Base.queue_adapter.enqueued_jobs.clear }

  it "returns 404 for create and retry when the walkthrough feature is disabled" do
    sign_in_as(user)
    walkthrough = create_walkthrough(chat: chat, state: "failed")
    PluginRecord.find_by!(name: "video_walkthroughs").update!(enabled: false)

    post "/api/v1/app/chats/#{chat.id}/video_walkthroughs", params: { file: upload_file }
    expect(response).to have_http_status(:not_found)
    # The plugin route dispatcher answers this for every disabled plugin, so
    # the controller no longer carries a guard of its own.
    expect(parse_body.dig("error", "code")).to eq("plugin_disabled")

    post "/api/v1/app/video_walkthroughs/#{walkthrough.id}/retry"
    expect(response).to have_http_status(:not_found)
    # The plugin route dispatcher answers this for every disabled plugin, so
    # the controller no longer carries a guard of its own.
    expect(parse_body.dig("error", "code")).to eq("plugin_disabled")
  end

  describe "POST /api/v1/app/chats/:chat_id/video_walkthroughs" do
    it "does not let a chat invocation token upload to another accessible chat", :skip_sign_in do
      other_chat = ChatSession.create!(user: user)
      token = McpInvocationContext.issue_for_app_chat(chat)

      expect {
        post "/api/v1/app/chats/#{other_chat.id}/video_walkthroughs",
             params: { file: upload_file },
             headers: { "Authorization" => "Bearer #{token}" }
      }.not_to change(VideoWalkthroughs::Walkthrough, :count)

      expect(response).to have_http_status(:forbidden)
    end

    it "creates the walkthrough, persists the note on the row, and enqueues analysis with just the id" do
      sign_in_as(user)

      post "/api/v1/app/chats/#{chat.id}/video_walkthroughs", params: {
        file: upload_file,
        title: "Checkout run",
        duration_seconds: "95",
        note: "Watch the save button"
      }

      expect(response).to have_http_status(:created)
      walkthrough = VideoWalkthroughs::Walkthrough.find(parse_body.dig("video_walkthrough", "id"))
      expect(walkthrough.chat_session).to eq(chat)
      expect(walkthrough.user).to eq(user)
      expect(walkthrough.state).to eq("uploaded")
      expect(walkthrough.byte_size).to eq("webm-bytes".bytesize)
      expect(walkthrough.content_type).to eq("video/webm")
      expect(walkthrough.duration_seconds).to eq(95)
      expect(walkthrough.title).to eq("Checkout run")
      expect(walkthrough.file.download).to eq("webm-bytes")
      # Regression: the note is PERSISTED on the row (not shipped as a
      # transient job kwarg) so a retry re-injects the user's guidance
      # instead of silently dropping it.
      expect(walkthrough.note).to eq("Watch the save button")

      expect(parse_body["video_walkthrough"]).to include(
        "id" => walkthrough.id,
        "chat_session_id" => chat.id,
        "state" => "uploaded",
        "title" => "Checkout run",
        "duration_seconds" => 95
      )

      expect(VideoWalkthroughs::AnalysisJob).to have_been_enqueued.with(walkthrough.id).once
    end

    it "422s with gemini_not_configured when the user has no Gemini key" do
      keyless = Factories.user
      keyless_chat = ChatSession.create!(user: keyless)
      sign_in_as(keyless)

      expect {
        post "/api/v1/app/chats/#{keyless_chat.id}/video_walkthroughs", params: { file: upload_file }
      }.not_to change(VideoWalkthroughs::Walkthrough, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("gemini_not_configured")
      expect(VideoWalkthroughs::AnalysisJob).not_to have_been_enqueued
    end

    def expect_rejected_upload(**params)
      sign_in_as(user)
      expect(ActiveStorage::Blob.service).not_to receive(:upload)
      expect {
        post "/api/v1/app/chats/#{chat.id}/video_walkthroughs", params: params
      }.not_to change(ActiveStorage::Blob, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
      expect(VideoWalkthroughs::Walkthrough.count).to eq(0)
      expect(VideoWalkthroughs::AnalysisJob).not_to have_been_enqueued
    end

    it "rejects a non-video content type before storage" do
      expect_rejected_upload(file: upload_file(name: "notes.txt", content_type: "text/plain", content: "not a video"))
      expect(parse_body.dig("error", "message")).to include("webm")
    end

    it "rejects excessive duration before storage" do
      expect_rejected_upload(file: upload_file, duration_seconds: VideoWalkthroughs::Walkthrough::MAX_DURATION_SECONDS + 1)
    end

    it "rejects oversized videos before storage" do
      # Exercise the actual validator without constructing a 500 MB request.
      allow_any_instance_of(ActionDispatch::Http::UploadedFile).to receive(:size)
        .and_return(VideoWalkthroughs::Walkthrough::MAX_FILE_SIZE + 1)
      expect_rejected_upload(file: upload_file)
    end

    it "422s with missing_file when no file is attached" do
      sign_in_as(user)

      expect {
        post "/api/v1/app/chats/#{chat.id}/video_walkthroughs", params: { title: "No video here" }
      }.not_to change(VideoWalkthroughs::Walkthrough, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("missing_file")
    end

    it "404s for another user's chat" do
      other = Factories.user(gemini_api_key: "gk-other")
      sign_in_as(other)

      expect {
        post "/api/v1/app/chats/#{chat.id}/video_walkthroughs", params: { file: upload_file }
      }.not_to change(VideoWalkthroughs::Walkthrough, :count)

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "POST /api/v1/app/video_walkthroughs/:id/retry" do
    it "resets a failed walkthrough to uploaded and re-enqueues analysis" do
      walkthrough = create_walkthrough(chat: chat, state: "failed", error_message: "quota busy")
      sign_in_as(user)

      post "/api/v1/app/video_walkthroughs/#{walkthrough.id}/retry"

      expect(response).to have_http_status(:ok)
      walkthrough.reload
      expect(walkthrough.state).to eq("uploaded")
      expect(walkthrough.error_message).to be_nil
      expect(parse_body["video_walkthrough"]).to include("id" => walkthrough.id, "state" => "uploaded")

      expect(VideoWalkthroughs::AnalysisJob).to have_been_enqueued.with(walkthrough.id).once
    end

    it "422s with not_retryable for an analyzed walkthrough" do
      walkthrough = create_walkthrough(chat: chat, state: "analyzed", analyzed_at: Time.current)
      sign_in_as(user)

      post "/api/v1/app/video_walkthroughs/#{walkthrough.id}/retry"

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("not_retryable")
      expect(walkthrough.reload.state).to eq("analyzed")
      expect(VideoWalkthroughs::AnalysisJob).not_to have_been_enqueued
    end

    it "404s for another user's walkthrough" do
      walkthrough = create_walkthrough(chat: chat, state: "failed", error_message: "boom")
      sign_in_as(Factories.user(gemini_api_key: "gk-other"))

      post "/api/v1/app/video_walkthroughs/#{walkthrough.id}/retry"

      expect(response).to have_http_status(:not_found)
      expect(walkthrough.reload.state).to eq("failed")
    end

    it "404s for another chat participant's walkthrough" do
      participant = Factories.user(gemini_api_key: "gk-participant")
      chat.chat_participants.create!(user: participant, role: "member")
      walkthrough = create_walkthrough(chat: chat, state: "failed", error_message: "quota busy")
      sign_in_as(participant)

      post "/api/v1/app/video_walkthroughs/#{walkthrough.id}/retry"

      expect(response).to have_http_status(:not_found)
      expect(walkthrough.reload.state).to eq("failed")
      expect(VideoWalkthroughs::AnalysisJob).not_to have_been_enqueued
    end

    # The blob is the only thing enabling re-analysis; once the prune job
    # purges it AND there's no cached analysis, retry has nothing to work with.
    it "422s with video_expired when the analysis is blank and the blob is gone" do
      walkthrough = create_walkthrough(chat: chat, state: "failed", error_message: "quota busy")
      walkthrough.file.purge
      expect(walkthrough.reload.file).not_to be_attached
      expect(walkthrough.analysis).to be_blank
      sign_in_as(user)

      post "/api/v1/app/video_walkthroughs/#{walkthrough.id}/retry"

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("video_expired")
      expect(walkthrough.reload.state).to eq("failed")
      expect(VideoWalkthroughs::AnalysisJob).not_to have_been_enqueued
    end

    # Re-delivery path: the earlier failure was in chat delivery, so the
    # analysis is already cached. Retry doesn't need the video and is allowed
    # even after the blob was pruned (the job skips Gemini and re-delivers).
    it "allows retry (200) when the analysis is present even though the blob is gone" do
      walkthrough = create_walkthrough(
        chat: chat, state: "failed", error_message: "posting failed",
        analysis: { "summary" => "cached", "issues" => [] }
      )
      walkthrough.file.purge
      expect(walkthrough.reload.file).not_to be_attached
      expect(walkthrough.analysis).to be_present
      sign_in_as(user)

      post "/api/v1/app/video_walkthroughs/#{walkthrough.id}/retry"

      expect(response).to have_http_status(:ok)
      walkthrough.reload
      expect(walkthrough.state).to eq("uploaded")
      expect(walkthrough.error_message).to be_nil
      expect(VideoWalkthroughs::AnalysisJob).to have_been_enqueued.with(walkthrough.id).once
    end
  end

  describe "POST /api/v1/app/credentials/test_gemini_key" do
    it "returns an ok credential_test payload when the key lists a video-capable flash model" do
      stub_models_for("gk-candidate", "gemini-3.5-flash", "gemini-embedding-001")
      sign_in_as(user)

      post "/api/v1/app/credentials/test_gemini_key", params: { gemini_api_key: "gk-candidate" }

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["credential_test"]).to include(
        "credential" => "gemini_api_key",
        "ok" => true
      )
      expect(body["credential_test"]["message"]).to include("gemini-3.5-flash")
      expect(body["credential_test"]["details"]).to include("model" => "gemini-3.5-flash", "models_available" => 2)
      expect(body["message"]).to eq(body["credential_test"]["message"])
    end
  end
  describe "Walkthrough Actions" do
    before { sign_in_as(user) }

    it "explains an expired current video and withdraws its stale retry" do
      failed = create_walkthrough(chat:, state: "failed")
      failed.file.purge
      target = { type: "walkthrough", id: failed.id.to_s, revision: VideoWalkthroughs::RecordingActions.revision(failed.reload) }
      body = { account: user.id, provider: "video_walkthroughs.recordings", selection: [], route: "/chats/#{chat.id}", current: target }
      post "/api/v1/app/actions/discover", params: body, as: :json
      expect(parse_body.fetch("rows")).to contain_exactly(include("key" => "retry", "disabled" => be_present))
      failed.update!(state: "analyzed")
      post "/api/v1/app/actions/discover", params: body, as: :json
      expect(parse_body.fetch("rows")).to be_empty
    end

    it "offers only the viewer's failed recordings in this chat and rejects superseded attempts" do
      failed = create_walkthrough(chat:, state: "failed")
      create_walkthrough(chat:, state: "failed", user: Factories.user)
      create_walkthrough(chat: ChatSession.create!(user: user), state: "failed")
      create_walkthrough(chat:, state: "analyzed")
      body = { account: user.id, provider: "video_walkthroughs.recordings", selection: [], route: "/chats/#{chat.id}",
        current: { type: "chat", id: chat.id.to_s, revision: "ready" } }
      post "/api/v1/app/actions/discover", params: body, as: :json
      expect(parse_body.fetch("rows").pluck("key")).to contain_exactly("record", "retry")
      post "/api/v1/app/actions/lookup", params: body.merge(query: "", command: "retry"), as: :json
      rows = parse_body.fetch("rows")
      expect(rows.pluck("id")).to eq([ failed.id.to_s ])
      guard = { action_account: user.id, chat_id: chat.id, action_revision: rows.first.fetch("revision") }
      path = "/api/v1/app/video_walkthroughs/#{failed.id}/retry"
      failed.update!(error_message: "New failure")
      post path, params: guard, as: :json
      expect(response).to have_http_status(:conflict)
      expect(failed.reload).to be_failed
      post path, params: guard.merge(action_revision: VideoWalkthroughs::RecordingActions.revision(failed)), as: :json
      expect(failed.reload).to be_uploaded
      expect(VideoWalkthroughs::AnalysisJob).to have_been_enqueued.with(failed.id).once
      PluginRecord.find_by!(name: "video_walkthroughs").update!(enabled: false)
      post "/api/v1/app/actions/discover", params: body, as: :json
      expect(response).to have_http_status(:conflict)
    end
  end
end
