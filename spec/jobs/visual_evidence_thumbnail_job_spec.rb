require "rails_helper"

RSpec.describe VisualEvidenceThumbnailJob do
  include ActiveJob::TestHelper

  let(:png) { Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=") }
  let(:run) { Factories.job.initial_run }

  # Recorded the way a browser capture records it: the row and its image in
  # one transaction.
  def record_evidence(image: png)
    WorkflowVisualEvidence.transaction do
      evidence = run.workflow.visual_evidences.create!(
        run:, step: run.step, sequence: 1, status: "draft", captured_at: Time.current,
        content_digest: Digest::SHA256.hexdigest(image)
      )
      evidence.image.attach(io: StringIO.new(image), filename: "evidence.png", content_type: "image/png")
      evidence
    end
  end

  def thumbnails_of(evidence)
    ActiveStorage::VariantRecord.where(blob_id: evidence.image.blob.id)
  end

  def thumbnail_download(evidence)
    StoredVariant.download!(evidence.image, WorkflowVisualEvidence::THUMBNAIL)
  end

  # Regression: thumbnails were made on their first view, three storage round
  # trips on the request path for every piece of evidence a review page shows.
  it "makes the thumbnail once evidence is recorded, and the thumbnail request serves it" do
    evidence = nil
    perform_enqueued_jobs(only: described_class) { evidence = record_evidence }

    made = thumbnails_of(evidence).sole
    expect(made.image).to be_attached
    expect(thumbnail_download(evidence)).to have_attributes(key: made.image.key, content_type: "image/png")
  end

  it "leaves a thumbnail already made alone" do
    evidence = record_evidence
    described_class.perform_now(evidence.id)
    made = thumbnails_of(evidence).sole.image.key

    expect { described_class.perform_now(evidence.id) }.not_to change(ActiveStorage::Blob, :count)
    expect(thumbnails_of(evidence).sole.image.key).to eq(made)
  end

  it "does nothing for evidence that is gone or has no image" do
    imageless = run.workflow.visual_evidences.create!(
      run:, step: run.step, sequence: 2, status: "draft", captured_at: Time.current, content_digest: "imageless"
    )

    expect { described_class.perform_now(imageless.id) }.not_to change(ActiveStorage::VariantRecord, :count)
    expect { described_class.perform_now(imageless.id + 1_000) }.not_to change(ActiveStorage::VariantRecord, :count)
  end

  it "tries again while storage is unavailable, then leaves the thumbnail to its first view" do
    evidence = record_evidence
    service = ActiveStorage::Blob.service
    allow(service).to receive(:upload).and_raise(Aws::S3::Errors::SlowDown.new(nil, "slow down"))

    expect { perform_enqueued_jobs(only: described_class) { described_class.perform_later(evidence.id) } }.not_to raise_error

    expect(performed_jobs.count { |job| job["job_class"] == described_class.name }).to be > 1
    expect(thumbnails_of(evidence)).to be_empty
    allow(service).to receive(:upload).and_call_original
    expect(thumbnail_download(evidence).data).to start_with("\x89PNG".b)
  end

  it "fails when the image cannot be made into a thumbnail" do
    evidence = record_evidence(image: "not a png")

    expect { described_class.perform_now(evidence.id) }.to raise_error(StandardError) { |error|
      expect(StorageConnectivity.transient_error?(error)).to be(false)
    }
    expect(thumbnails_of(evidence)).to be_empty
  end
end
