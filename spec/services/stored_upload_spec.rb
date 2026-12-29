require "rails_helper"

RSpec.describe StoredUpload do
  it "stores the bytes and returns a saved blob ready to attach" do
    blob = described_class.blob!(io: StringIO.new("hello"), filename: "note.txt", content_type: "text/plain", metadata: { "k" => "v" })

    expect(blob).to be_persisted
    expect(blob.download).to eq("hello")
    expect(blob.metadata).to include("k" => "v")
    expect(blob.checksum).to eq(Digest::MD5.base64digest("hello"))
  end

  # Regression: create_and_upload! and attach(io:) saved rows before the
  # upload, so a storage outage left rows whose files never arrived.
  it "records nothing when the upload fails" do
    allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(Errno::ETIMEDOUT, "minio:9000")

    expect {
      described_class.blob!(io: StringIO.new("hello"), filename: "lost.txt")
    }.to raise_error(Errno::ETIMEDOUT)

    expect(ActiveStorage::Blob.where(filename: "lost.txt")).to be_empty
  end

  it "stores an uploaded request file under its original name and type" do
    upload = Rack::Test::UploadedFile.new(StringIO.new("pdf-bytes"), "application/pdf", original_filename: "report.pdf")

    blob = described_class.from_upload!(upload)

    expect(blob).to have_attributes(filename: ActiveStorage::Filename.new("report.pdf"), content_type: "application/pdf")
    expect(blob.download).to eq("pdf-bytes")
  end

  it "refuses to replace an existing record's file through the creation helper" do
    document = Factories.user.documents.build(kind: "file")
    described_class.save_document!(document, io: StringIO.new("original"), filename: "original.txt", content_type: "text/plain")

    expect(ActiveStorage::Blob.service).not_to receive(:upload)
    expect {
      described_class.save_with_file(document, io: StringIO.new("replacement"), filename: "new.txt", content_type: "text/plain")
    }.to raise_error(ArgumentError, "expected a new record")
    expect(document.file.download).to eq("original")
  end

  describe ".save_document" do
    let(:document) { Factories.user.documents.build(kind: "file") }
    let(:upload) { Rack::Test::UploadedFile.new(StringIO.new("notes"), "text/plain", original_filename: "notes.txt") }

    it "removes the uploaded object when the final save is refused" do
      allow(document).to receive(:save).and_return(false)
      expect {
        expect(described_class.save_document(document, upload)).to be_falsey
      }.not_to change(ActiveStorage::Blob, :count)
      expect(document.file.blob.service.exist?(document.file.blob.key)).to be(false)
    end

    it "removes the uploaded object on an enclosing transaction rollback" do
      key = nil
      expect {
        Document.transaction(requires_new: true) do
          expect(described_class.save_document(document, upload)).to be(true)
          key = document.file.blob.key
          expect(document.file.download).to eq("notes")
          raise ActiveRecord::Rollback
        end
      }.not_to change(ActiveStorage::Blob, :count)
      expect(ActiveStorage::Blob.service.exist?(key)).to be(false)
    end
  end

  it "leaves no attachment behind when a record's upload fails" do
    job = Factories.job_record
    allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(Errno::ETIMEDOUT, "minio:9000")

    expect {
      attachment = job.job_attachments.build(attachment_type: "uploaded_file")
      attachment.file.attach(described_class.blob!(io: StringIO.new("x"), filename: "a.txt"))
      attachment.save!
    }.to raise_error(Errno::ETIMEDOUT)

    expect(ActiveStorage::Attachment.where(record_type: "JobAttachment")).to be_empty
  end
end
