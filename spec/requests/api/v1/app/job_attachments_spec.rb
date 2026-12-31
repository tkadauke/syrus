require "rails_helper"
require "support/app_user_broadcasts"

RSpec.describe "App API job attachments", :app_events, type: :request do
  include AppUserBroadcasts

  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job) { Factories.job_record(repository: repo, issue_number: 42) }

  before { sign_in_as(user) }

  def parse_body = JSON.parse(response.body)
  def app_attachments_path(job_record) = "/api/v1/app/jobs/#{job_record.id}/attachments"
  def app_attachment_path(job_record, attachment) = "/api/v1/app/jobs/#{job_record.id}/attachments/#{attachment.id}"
  def app_attachment_file_path(job_record, attachment) = "/api/v1/app/jobs/#{job_record.id}/attachments/#{attachment.id}/file"
  def app_attachment_content_path(job_record, attachment) = "/api/v1/app/jobs/#{job_record.id}/attachments/#{attachment.id}/content"

  def upload_file(name: "notes.md", content_type: "text/markdown", content: "# Notes")
    file = Tempfile.new([ "job-attachment", File.extname(name) ])
    file.binmode
    file.write(content)
    file.rewind
    Rack::Test::UploadedFile.new(file.path, content_type, original_filename: name)
  end

  it "rejects uploads to a full Job before storing any bytes" do
    stub_const("Document::MAX_ATTACHMENTS_PER_JOB", 1)
    post app_attachments_path(job), params: { job_attachment: { files: [ upload_file ] } }
    expect(response).to have_http_status(:ok)

    expect(ActiveStorage::Blob.service).not_to receive(:upload)
    expect {
      post app_attachments_path(job), params: { job_attachment: { files: [ upload_file(name: "extra.txt") ] } }
    }.not_to change(ActiveStorage::Blob, :count)
    expect(response).to have_http_status(:unprocessable_content)
    expect(job.documents.sole.file.download).to eq("# Notes")
  end

  it "adds file attachments to one of the current user's jobs" do
    events = user_broadcasts(user) do
      expect {
        post app_attachments_path(job),
             params: {
               job_attachment: {
                 files: [ upload_file ]
               }
             }
      }.to change(Document, :count).by(1)
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => job.id, "changed" => include("attachments"),
        "payload" => include("attachments_count" => 1))
    )

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["message"]).to eq("Attachment added.")
    expect(body.dig("job", "attachments_count")).to eq(1)
    expect(body["attachments"].map { |attachment| attachment["kind"] }).to contain_exactly("file")
    expect(body["attachments"]).to include(
      include(
        "filename" => "notes.md",
        "file_path" => %r{\A/api/v1/app/jobs/#{job.id}/attachments/\d+/file\z},
        "app_delete_path" => %r{\A/api/v1/app/jobs/#{job.id}/attachments/\d+\z}
      )
    )
    expect(body["attachments"].first).not_to have_key("delete_path")
  end

  it "downloads non-previewable attachment files with restrictive browser headers" do
    attachment = job.job_attachments.build(attachment_type: "uploaded_file")
    attachment.file.attach(
      io: StringIO.new("hello from storage"),
      filename: "notes.txt",
      content_type: "text/plain"
    )
    attachment.save!

    get app_attachment_file_path(job, attachment)

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/plain")
    expect(response.headers["Content-Disposition"]).to include("attachment")
    expect(response.headers["Content-Disposition"]).to include("notes.txt")
    expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
    expect(response.headers["Content-Security-Policy"]).to eq("sandbox")
    expect(response.headers["Cache-Control"]).to include("private", "max-age=31536000", "immutable")
    expect(response.body).to eq("hello from storage")
  end

  {
    "page.html" => "text/html",
    "code.js" => "text/javascript",
    "vector.svg" => "image/svg+xml"
  }.each do |filename, content_type|
    it "never serves #{content_type} attachments inline" do
      attachment = job.job_attachments.build(attachment_type: "uploaded_file")
      attachment.file.attach(io: StringIO.new("unsafe"), filename: filename, content_type: content_type)
      attachment.save!

      get app_attachment_file_path(job, attachment), headers: { "X-Requested-With" => "XMLHttpRequest" }

      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Disposition"]).to include("attachment")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.headers["Content-Security-Policy"]).to eq("sandbox")
    end
  end

  %w[application/pdf image/gif image/jpeg image/png image/webp].each do |content_type|
    it "allows #{content_type} attachments inline inside a sandbox" do
      extension = Rack::Mime::MIME_TYPES.key(content_type)&.delete_prefix(".") || "bin"
      attachment = job.job_attachments.build(attachment_type: "uploaded_file")
      attachment.file.attach(io: StringIO.new("preview"), filename: "preview.#{extension}", content_type: content_type)
      attachment.save!

      get app_attachment_file_path(job, attachment)

      expect(response.headers["Content-Disposition"]).to include("inline")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.headers["Content-Security-Policy"]).to eq("sandbox")
    end
  end

  it "returns markdown attachment content as JSON for the shared file preview modal" do
    attachment = job.job_attachments.build(attachment_type: "uploaded_file")
    attachment.file.attach(
      io: StringIO.new("# Notes\n\nHello"),
      filename: "notes.md",
      content_type: "text/markdown"
    )
    attachment.save!

    get app_attachment_content_path(job, attachment)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to eq(
      "v" => 1,
      "path" => "notes.md",
      "content" => "# Notes\n\nHello",
      "binary" => false,
      "too_large" => false
    )
    expect(response.headers["Cache-Control"]).to include("private", "max-age=31536000", "immutable")

    get app_attachment_content_path(job, attachment), headers: { "If-None-Match" => response.headers.fetch("ETag") }

    expect(response).to have_http_status(:not_modified)
    expect(response.body).to be_empty
  end

  it "does not expose cache metadata before authorizing attachment access" do
    attachment = job.job_attachments.build(attachment_type: "uploaded_file", title: "Private")
    attachment.file.attach(io: StringIO.new("private"), filename: "private.txt", content_type: "text/plain")
    attachment.save!
    delete "/session"

    get app_attachment_file_path(job, attachment)

    expect(response).to have_http_status(:unauthorized)
    expect(response.headers).not_to include("ETag")
    expect(response.headers["Cache-Control"]).to eq("no-cache")
  end

  it "flags binary attachment content instead of inlining it" do
    attachment = job.job_attachments.build(attachment_type: "uploaded_file")
    attachment.file.attach(
      io: StringIO.new("\x89PNG\x00binary"),
      filename: "screenshot.png",
      content_type: "image/png"
    )
    attachment.save!

    get app_attachment_content_path(job, attachment)

    expect(response).to have_http_status(:ok)
    expect(parse_body).to eq("v" => 1, "path" => "screenshot.png", "content" => nil, "binary" => true, "too_large" => false)
  end

  it "flags oversized attachment content instead of downloading it" do
    attachment = job.job_attachments.build(attachment_type: "uploaded_file")
    attachment.file.attach(
      io: StringIO.new("x" * (Document::MAX_PREVIEW_SIZE + 1)),
      filename: "huge.txt",
      content_type: "text/plain"
    )
    attachment.save!

    get app_attachment_content_path(job, attachment)

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body).to include("path" => "huge.txt", "content" => nil, "binary" => false, "too_large" => true)
    expect(body["size"]).to eq(Document::MAX_PREVIEW_SIZE + 1)
  end

  it "exposes a content_path for uploaded attachments" do
    file_attachment = job.job_attachments.build(attachment_type: "uploaded_file")
    file_attachment.file.attach(io: StringIO.new("hello"), filename: "notes.txt", content_type: "text/plain")
    file_attachment.save!
    get app_attachment_content_path(job, file_attachment)
    expect(response).to have_http_status(:ok)

    post app_attachments_path(job),
         params: { job_attachment: { files: [ upload_file(name: "other.txt", content_type: "text/plain") ] } }
    attachments = parse_body["attachments"]
    expect(attachments.find { |a| a["id"] == file_attachment.id }["content_path"]).to eq(app_attachment_content_path(job, file_attachment))
  end

  it "does not serve another user's attachment content" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
    other_job = Factories.job_record(repository: other_repo, issue_number: 99)
    attachment = other_job.job_attachments.build(attachment_type: "uploaded_file")
    attachment.file.attach(io: StringIO.new("secret"), filename: "secret.txt", content_type: "text/plain")
    attachment.save!

    get app_attachment_content_path(other_job, attachment)

    expect(response).to have_http_status(:not_found)
  end

  it "rejects empty attachment submissions" do
    job
    events = user_broadcasts(user) do
      expect {
        post app_attachments_path(job), params: { job_attachment: {} }, as: :json
      }.not_to change(Document, :count)
    end
    expect(events).not_to include(
      include("type" => "updated", "resource" => "job", "id" => job.id, "changed" => include("attachments"))
    )

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body).to include(
      "v" => ApiVersion::CURRENT,
      "error" => include("code" => "validation_failed", "message" => be_present)
    )
  end

  it "removes one of the current user's job attachments" do
    attachment = job.job_attachments.build(attachment_type: "uploaded_file")
    attachment.file.attach(io: StringIO.new("context"), filename: "context.txt", content_type: "text/plain")
    attachment.save!
    events = user_broadcasts(user) do
      expect {
        delete app_attachment_path(job, attachment), as: :json
      }.to change(Document, :count).by(-1)
    end
    expect(events).to include(
      include("type" => "updated", "resource" => "job", "id" => job.id, "changed" => include("attachments"),
        "payload" => include("attachments_count" => 0))
    )

    expect(response).to have_http_status(:ok)
    expect(parse_body).to include(
      "message" => "Attachment removed.",
      "attachments" => [],
      "job" => include("attachments_count" => 0)
    )
  end

  it "does not expose another user's job" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
    other_job = Factories.job_record(repository: other_repo, issue_number: 99)

    post app_attachments_path(other_job),
         params: { job_attachment: { files: [ upload_file ] } },
         as: :json

    expect(response).to have_http_status(:not_found)
    expect(job.job_attachments).to be_empty
    expect(other_job.job_attachments).to be_empty
  end

  it "does not serve another user's attachment file" do
    other_user = Factories.user
    other_repo = Factories.repository(user: other_user, owner: "globex", name: "private")
    other_job = Factories.job_record(repository: other_repo, issue_number: 99)
    attachment = other_job.job_attachments.build(attachment_type: "uploaded_file")
    attachment.file.attach(
      io: StringIO.new("secret"),
      filename: "secret.txt",
      content_type: "text/plain"
    )
    attachment.save!

    get app_attachment_file_path(other_job, attachment)

    expect(response).to have_http_status(:not_found)
  end
end
