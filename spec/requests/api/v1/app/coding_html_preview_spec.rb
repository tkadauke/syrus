require "rails_helper"

RSpec.describe "POST /api/v1/app/chats/:id/coding_html_preview", type: :request do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:chat) do
    ChatSession.create!(user: user, repository: repository, coding_relay_address: "127.0.0.1:9283", coding_relay_token: "test-relay-token")
  end
  let(:relay_url) { "http://127.0.0.1:9283/workspace/html-preview" }
  let(:sha) { "a" * 40 }

  def bundle(files = { "index.html" => "<h1>hi</h1>", "app.js" => "1" }, revision: sha)
    { root: "site", entry: "index.html", revision: revision, truncated: false, skipped: [],
      files: files.transform_values { |body| Base64.strict_encode64(body) } }
  end

  def stub_relay(status: 200, body: bundle, query: {})
    stub_request(:get, relay_url)
      .with(query: hash_including({ "session_id" => chat.id.to_s, "path" => "site/index.html" }.merge(query)),
        headers: { "Authorization" => "Bearer test-relay-token" })
      .to_return(status: status, body: body.to_json)
  end

  def open_preview(**params)
    post "/api/v1/app/chats/#{chat.id}/coding_html_preview", params: { path: "site/index.html" }.merge(params)
  end

  def prefer(mode)
    RepositoryPreviewPreference.create!(user: user, repository: repository, mode: mode)
  end

  it "requires authentication" do
    open_preview

    expect(response).to have_http_status(:unauthorized)
  end

  it "asks first when the default is ask and no override is given, without touching the relay" do
    sign_in_as(user)

    expect { open_preview }.not_to change(PreviewPanel, :count)

    expect(response).to have_http_status(:conflict)
    expect(JSON.parse(response.body).dig("error", "code")).to eq("preview_mode_required")
    expect(WebMock).not_to have_requested(:get, relay_url)
  end

  it "uses the stored default for a planning-mode chat (no coding checkout branch)" do
    sign_in_as(user)
    prefer("static")
    stub_relay

    open_preview

    expect(response).to have_http_status(:ok)
    body = JSON.parse(response.body)
    expect(chat.coding_checkout_branch).to be_blank
    expect(body).to include("execution_mode" => "static", "mode_source" => "default", "revision" => sha, "root" => "site", "entry" => "index.html")
    expect(body["panel"]).to include("entry_viewer_kind" => "html", "execution_mode" => "static")
    expect(body["panel"]["app_token_path"]).to eq("/api/v1/app/preview_panels/#{body["panel"]["id"]}/token")
    expect(PreviewPanel.find(body["panel"]["id"])).to be_repository_file
  end

  it "lets a temporary override beat the default, including for ask" do
    sign_in_as(user)
    prefer("static")
    stub_relay

    open_preview(mode: "interactive")

    expect(JSON.parse(response.body)).to include("execution_mode" => "interactive", "mode_source" => "override")
    expect(RepositoryPreviewPreference.find_by!(user: user, repository: repository).mode).to eq("static")

    prefer_ask = RepositoryPreviewPreference.find_by!(user: user, repository: repository)
    prefer_ask.update!(mode: "ask")
    open_preview(mode: "static")
    expect(JSON.parse(response.body)).to include("execution_mode" => "static", "mode_source" => "override")
  end

  it "works for a Coding Mode checkout and binds the preview to the selected commit" do
    chat.update!(coding_checkout_branch: "syrus/chat-1")
    sign_in_as(user)
    prefer("interactive")
    stub_relay(query: { "ref" => sha })

    open_preview(ref: sha)

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)).to include("revision" => sha, "execution_mode" => "interactive")
  end

  it "publishes a new version when the selected ref moves" do
    sign_in_as(user)
    prefer("static")
    stub_relay(body: bundle(revision: "1" * 40), query: { "ref" => "1" * 40 })
    stub_relay(body: bundle({ "index.html" => "v2" }, revision: "2" * 40), query: { "ref" => "2" * 40 })

    open_preview(ref: "1" * 40)
    first = JSON.parse(response.body)
    open_preview(ref: "2" * 40)
    second = JSON.parse(response.body)

    expect(second["panel"]["id"]).to eq(first["panel"]["id"])
    expect(second["version_id"]).not_to eq(first["version_id"])
    expect(PreviewPanel.find(first["panel"]["id"]).current_version.source_revision).to eq("2" * 40)
  end

  it "does not list the snapshot as a chat mockup tab" do
    sign_in_as(user)
    prefer("static")
    stub_relay

    open_preview
    get "/api/v1/app/chats/#{chat.id}"

    expect(JSON.parse(response.body)["preview_panels"] || []).to eq([])
  end

  it "reports relay unavailability so the viewer can retry" do
    sign_in_as(user)
    prefer("static")
    chat.update!(coding_relay_address: nil, coding_relay_token: nil)

    open_preview

    expect(response).to have_http_status(:service_unavailable)
    expect(JSON.parse(response.body).dig("error", "code")).to eq("relay_unavailable")
  end

  it "maps relay failures to distinct responses" do
    sign_in_as(user)
    prefer("static")

    { 413 => :content_too_large, 403 => :forbidden, 415 => :unsupported_media_type, 404 => :not_found, 500 => :service_unavailable }.each do |relay_status, http_status|
      stub_relay(status: relay_status, body: {})
      open_preview
      expect(response).to have_http_status(http_status), "relay #{relay_status}"
    end
  end

  it "rejects a bundle that exceeds the web-side limits" do
    sign_in_as(user)
    prefer("static")
    stub_const("ChatWorkspace::PREVIEW_MAX_FILES", 1)
    stub_relay

    open_preview

    expect(response).to have_http_status(:content_too_large)
  end

  it "requires a repository and a path" do
    sign_in_as(user)
    prefer("static")
    bare = ChatSession.create!(user: user)

    post "/api/v1/app/chats/#{bare.id}/coding_html_preview", params: { path: "a.html" }
    expect(response).to have_http_status(:not_found)

    post "/api/v1/app/chats/#{chat.id}/coding_html_preview", params: { path: "" }
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "does not let another user's chat be previewed" do
    sign_in_as(Factories.user(email_address: "intruder@example.com"))

    open_preview(mode: "static")

    expect(response).to have_http_status(:not_found)
  end

  describe "minting a token for the snapshot" do
    before do
      sign_in_as(user)
      prefer("static")
      stub_relay
      open_preview
      @panel_id = JSON.parse(response.body).dig("panel", "id")
    end

    it "refuses to guess a mode" do
      post "/api/v1/app/preview_panels/#{@panel_id}/token"

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body).dig("error", "code")).to eq("preview_mode_required")
    end

    it "mints a static token with no capability bootstrap" do
      post "/api/v1/app/preview_panels/#{@panel_id}/token", params: { mode: "static" }

      expect(response).to have_http_status(:ok)
      token = JSON.parse(response.body)["token"]
      expect(PreviewPanel::AccessToken.mode_for(token)).to eq("static")
      expect(PreviewPanel::AccessToken.viewer_id_for(token)).to be_nil
    end

    it "keeps the snapshot private" do
      patch "/api/v1/app/preview_panels/#{@panel_id}", params: { visibility: "public" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(PreviewPanel.find(@panel_id)).to be_private
    end

    it "is not reachable through the chat's mockup endpoints" do
      post "/api/v1/app/chats/#{chat.id}/preview_panels/#{@panel_id}/token", params: { mode: "static" }

      expect(response).to have_http_status(:not_found)
    end
  end
end
