require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Incident media", type: :request do
  include ActiveJob::TestHelper
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: user) }
  let(:chat) { ChatSession.create!(user: user, repository: repo) }
  let(:incident) do
    Incidents::Incident.create!(title: "Outage", level: "L2", impact: "Slow", lead_user_id: user.id,
      incident_repositories: [ Incidents::IncidentRepository.new(repository: repo) ])
  end
  let(:path) { "/api/v1/app/incidents/#{incident.display_id}" }

  before do
    Incidents.register! unless PluginRecord.exists?(name: "incidents")
    PluginRecord.find_by!(name: "incidents").update!(enabled: true)
    Incidents::Responder.create!(incident: incident, user_id: user.id)
    sign_in_as(user)
  end

  let(:png) { Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=") }

  def upload(bytes = png, name: "chart.png", status: 200, **fields)
    file = Rack::Test::UploadedFile.new(StringIO.new(bytes), "image/png", true, original_filename: name)
    post "#{path}/media", params: { payload: file, body: "Error rate", idempotency_key: "retry" }.merge(fields)
    expect(response.status).to eq(status), response.body
    response.parsed_body
  end

  it "publishes once, links to the reply and erases the original and generated preview" do
    post "#{path}/timeline", params: { operation: "comment", body: "What changed?" }, as: :json
    parent = response.parsed_body.fetch("entry_id")
    result = upload(parent_id: parent)
    expect(Incidents::SearchIndex.search("Error rate", user: user)).to include(
      include(incident_id: incident.id, suffix: "?entry=#{result['entry_id']}#timeline"))
    expect(ActiveStorage::Blob.service).not_to receive(:upload)
    expect(upload(parent_id: parent)).to eq(result)
    upload(body: "Changed", status: 409)
    expect(Incidents::TimelineEntry.count).to eq(2)
    get "#{path}/timeline", params: { entry_id: parent }
    expect(response.parsed_body["items"].last.dig("media", "id")).to eq(result["media_id"])
    get "#{path}/media"
    expect(response.parsed_body["items"].sole).to include("filename" => "chart.png", "caption" => "Error rate",
      "user_id" => user.id, "entry_id" => result["entry_id"], "recorded_at" => be_present)
    url = "#{path}/media/#{result['media_id']}"
    get url, params: { preview: 1 }
    expect(response.media_type).to eq("image/png")
    expect(response.headers["Cache-Control"]).to include("no-store")
    blob = Incidents::Upload.sole.file.blob
    perform_enqueued_jobs(only: ActiveStorage::PurgeJob) do
      post "#{path}/timeline", params: { operation: "redact", entry_id: result["entry_id"], version: 0, reason: "secret" }, as: :json
      expect(response.status).to eq(200)
    end
    expect(blob.service.exist?(blob.key)).to be(false)
    expect(Incidents::SearchIndex.search("Error rate", user: user)).to be_empty
    [ url, "#{url}?preview=1" ].each do |address|
      get address
      expect(response.status).to eq(404)
    end
    get "#{path}/media"
    expect(response.parsed_body["items"]).to be_empty
    upload(parent_id: parent, status: 409)
  end

  it "checks the current audience for historical files, previews and downloads" do
    newcomer = Factories.user(admin: false)
    other = Factories.repository(user: user)
    RepositoryMembership.create!(user: newcomer, repository: other, role: "read")
    url = "#{path}/media/#{upload.fetch('media_id')}"
    base = "/api/v1/app/incident_decisions"
    post base, params: { operation: "expand_audience", incident_id: incident.id, rationale: "Dependencies",
      evidence: "Both failed", idempotency_key: "expand", proposal: { repository_id: other.id } }, as: :json
    row = response.parsed_body.fetch("decision")
    post "#{base}/#{row['id']}/decide", params: { outcome: "accepted", revision: row["revision"] }, as: :json
    expect(response.status).to eq(200)
    sign_in_as(newcomer)
    get "#{path}/media"
    expect(response.parsed_body["items"].sole["caption"]).to eq("Error rate")
    get url
    expect(response.body.b).to eq(png)
    expect(response.headers["Content-Disposition"]).to start_with("attachment")
    sign_in_as(user)
    post "#{path}/participants", params: { operation: "remove_repository", repository_id: other.id, reason: "Recovered" }, as: :json
    expect(response.status).to eq(200)
    sign_in_as(newcomer)
    [ "#{path}/media", url, "#{url}?preview=1" ].each do |address|
      get address
      expect(response.status).to eq(404)
    end
  end

  it "serves clip ranges for mobile playback and forces ordinary files to download" do
    # The MP4 file type box is enough to exercise signature detection and byte serving.
    clip = Base64.strict_decode64("AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAAtFtZGF0")
    id = upload(clip, name: "screen.mp4").fetch("media_id")
    get "#{path}/media/#{id}?preview=1", headers: { "Range" => "bytes=2-7" }
    expect(response.status).to eq(206)
    expect(response.media_type).to eq("video/mp4")
    expect(response.headers["Content-Range"]).to eq("bytes 2-7/#{clip.size}")
    expect(response.body.b).to eq(clip[2..7])
    id = upload("<script>alert(1)</script>", name: "debug.txt", idempotency_key: "txt").fetch("media_id")
    get "#{path}/media/#{id}?preview=1"
    expect(response.media_type).to eq("application/octet-stream")
    expect(response.headers["Content-Disposition"]).to start_with("attachment")
    expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
  end

  it "rejects spoofed and oversized files and publishes nothing on storage interruption" do
    upload("before\0after", name: "trace.log", status: 422)
    upload("\xff".b, name: "trace.log", status: 422)
    upload("<svg/>", status: 422)
    upload(png[0, 16], status: 422)
    upload("hello", name: "file.html", status: 422)
    stub_const("Incidents::MediaFile::LIMIT", png.bytesize)
    upload(png + "x", status: 422)
    allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(Errno::ETIMEDOUT)
    expect { upload(status: 422) }.not_to change(ActiveStorage::Blob, :count)
    expect(Incidents::TimelineEntry.count).to eq(0)
  end

  it "scopes agent attachments and chunk reads and masks secrets in ordinary evidence" do
    tools = Incidents::ChatToolSet.new
    call = ->(verb, **args) { tools.handle("#{verb}_incident_media", args.merge(incident: incident.display_id), { chat_session: chat }) }
    result = call.call("attach", filename: "trace.log", body: "Logs", idempotency_key: "log",
      data_base64: Base64.strict_encode64("access_token=synthetic123"))
    expect(result.error?).to be_falsey
    item = JSON.parse(call.call("list").content.first[:text])["items"].sole
    expect(item["actor_kind"]).to eq("agent")
    data = JSON.parse(call.call("read", media_id: item["id"]).content.first[:text])
    expect(Base64.strict_decode64(data.fetch("data_base64"))).not_to include("synthetic123")
    other = ChatSession.create!(user: user, repository: Factories.repository(user: user))
    expect(tools.handle("read_incident_media", { incident: incident.display_id, media_id: item["id"] }, { chat_session: other }).error?).to be(true)
  end
end
