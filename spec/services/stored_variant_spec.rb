require "rails_helper"

RSpec.describe StoredVariant do
  let(:png) { Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=") }
  let(:transformations) { { resize_to_limit: [ 640, 480 ] } }
  let!(:blob) { StoredUpload.blob!(io: StringIO.new(png), filename: "shot.png", content_type: "image/png") }

  def variant_records
    ActiveStorage::VariantRecord.where(blob_id: blob.id)
  end

  it "processes, stores and records a variant, then serves the recorded one" do
    first = described_class.download!(blob, transformations)

    expect(first.content_type).to eq("image/png")
    expect(first.data).to start_with("\x89PNG".b)
    expect(variant_records.count).to eq(1)

    second = nil
    expect { second = described_class.download!(blob, transformations) }.not_to change(ActiveStorage::Blob, :count)
    expect(second).to eq(first)
  end

  it "prepares a variant that a later download serves without processing it again" do
    prepared = described_class.prepare!(blob, transformations)

    expect(prepared.image).to be_attached
    expect { described_class.prepare!(blob, transformations) }.not_to change(ActiveStorage::Blob, :count)
    downloaded = nil
    expect { downloaded = described_class.download!(blob, transformations) }.not_to change(ActiveStorage::Blob, :count)
    expect(downloaded.key).to eq(prepared.image.key)
  end

  it "prepares a variant again when its recorded file has no attachment" do
    stale = described_class.prepare!(blob, transformations)
    stale.image.detach

    prepared = described_class.prepare!(blob.reload, transformations)

    expect(prepared.image).to be_attached
    expect(variant_records.count).to eq(1)
  end

  # Regression: VariantWithRecord#processed committed the VariantRecord before
  # uploading its image, so a storage stall mid-upload left a record with no
  # file, and every later thumbnail request answered file_missing.
  it "records nothing when storing the variant fails" do
    service = ActiveStorage::Blob.service
    allow(service).to receive(:upload).and_raise(Aws::S3::Errors::IncompleteBody.new(nil, "short body"))

    expect { described_class.download!(blob, transformations) }.to raise_error(Aws::S3::Errors::IncompleteBody)
    expect(variant_records).to be_empty

    allow(service).to receive(:upload).and_call_original
    expect(described_class.download!(blob, transformations).data).to start_with("\x89PNG".b)
  end

  # Regression: a variant record whose file never reached storage was served
  # as missing forever, because only the record's presence was checked.
  it "replaces a recorded variant whose file is missing from storage" do
    stale = blob.variant(transformations).processed
    stale_image_blob = stale.image.blob
    ActiveStorage::Blob.service.delete(stale.key)

    result = described_class.download!(blob.reload, transformations)

    expect(result.data).to start_with("\x89PNG".b)
    expect(result.key).not_to eq(stale_image_blob.key)
    expect(variant_records.count).to eq(1)
    expect(ActiveStorage::Blob.exists?(stale_image_blob.id)).to be(false)
  end

  it "keeps the copy a concurrent request recorded first" do
    winner = blob.variant(transformations).processed.image.blob
    allow(blob.variant_records).to receive(:find_by).and_return(nil)

    result = described_class.download!(blob, transformations)

    expect(result.key).to eq(winner.key)
    expect(ActiveStorage::Blob.where(filename: "shot.png").where.not(id: [ blob.id, winner.id ])).to be_empty
  end
end
