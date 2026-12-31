require "rails_helper"

RSpec.describe Document, type: :model do
  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job(repository: repo) }

  def upload(filename: "notes.txt", content_type: "text/plain", content: "hello")
    Rack::Test::UploadedFile.new(
      StringIO.new(content),
      content_type,
      original_filename: filename
    )
  end

  it "attaches to a User" do
    document = user.documents.create!(
      kind: "file",
      user: user,
      file: upload
    )

    expect(document.attachable).to eq(user)
    expect(document.title).to eq("notes.txt")
  end

  it "attaches to a Repository" do
    document = repo.documents.create!(
      kind: "file",
      user: user,
      file: upload
    )

    expect(document.attachable).to eq(repo)
    expect(repo.repository_documents).to include(document)
  end

  it "attaches to a Job" do
    document = job.documents.create!(
      kind: "file",
      user: user,
      file: upload
    )

    expect(document.attachable).to eq(job)
    expect(job.job_attachments).to include(document)
  end

  describe "ACCEPTED_FILE_CONTENT_TYPES" do
    it "accepts text/html, text/css, and text/javascript (preview panel mockup files)" do
      %w[text/html text/css text/javascript].each do |content_type|
        document = job.documents.create!(
          kind: "file",
          user: user,
          file: upload(filename: "mockup.#{content_type.split('/').last}", content_type: content_type, content: "body {}")
        )

        expect(document).to be_valid
      end
    end

    it "rejects an unsupported content type" do
      document = job.job_attachments.build(
        kind: "file",
        user: user,
        file: upload(filename: "archive.zip", content_type: "application/zip", content: "PK")
      )

      expect(document).not_to be_valid
      expect(document.errors.where(:file, :unsupported_file_type)).to be_present
    end
  end

  it "localizes attachment limit interpolation in German and Latin" do
    document = job.documents.build(kind: "file", user: user, file: upload)
    Document::MAX_ATTACHMENTS_PER_JOB.times do |index|
      job.documents.create!(kind: "file", user: user, file: upload(filename: "#{index}.txt"))
    end

    expect(I18n.with_locale(:de) { document.valid?; document.errors[:base] }).to include("Jobs dürfen höchstens 10 Anhänge haben")
    expect(I18n.with_locale(:la) { document.valid?; document.errors[:base] }).to include("Jobs non plus quam 10 adiuncta habere possunt")
  end

  it "rejects oversized pending snapshot content with localized errors" do
    document = job.documents.build(
      kind: "pending_snapshot",
      user: user,
      content_cache: "x" * (Document::MAX_CONTENT_CACHE_SIZE + 1)
    )

    expect(I18n.with_locale(:en) { document.valid?; document.errors[:content_cache] }).to include("must be 64 KB or smaller")
    expect(I18n.with_locale(:de) { document.valid?; document.errors[:content_cache] }).to include("darf höchstens 64 KB groß sein")
    expect(I18n.with_locale(:la) { document.valid?; document.errors[:content_cache] }).to include("non maius quam 64 KB esse debet")
  end

  it "rejects the removed Google Doc kind" do
    document = user.documents.build(kind: "google_doc", user: user)

    expect(document).not_to be_valid
    expect(document.errors[:kind]).to be_present
  end
end
