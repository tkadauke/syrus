# Processes and downloads an image variant with its bytes stored before any
# row refers to them, the way StoredUpload stores uploads.
#
# ActiveStorage::VariantWithRecord#processed records first: it creates the
# VariantRecord and attaches the transformed image with attach(io:), which
# commits the rows and uploads afterwards. When storage fails mid-upload the
# record stays and points at a file that never arrived, and because processed?
# checks only for the record, every later request skips processing and fails
# to download. That is how a midnight storage stall left visual-review
# thumbnails missing while their originals were intact.
#
# Here the transformed bytes are uploaded first and recorded only once stored,
# so a storage failure records nothing and the next request processes again.
# A variant whose file is missing (left by the old path, or deleted under it)
# is discarded and processed again instead of failing forever.
#
# spec/architecture/upload_first_spec.rb keeps variant processing on this path.
module StoredVariant
  Download = Data.define(:data, :content_type, :key)

  module_function

  def download!(attachable, transformations)
    variant = attachable.variant(transformations)
    record = find_record(variant)

    if record
      begin
        return download_record(record) if record.image.attached?
      rescue ActiveStorage::FileNotFoundError
        # Fall through: discard the record that points at nothing.
      end
      discard!(record)
    end

    download_record(process!(variant))
  end

  # Makes the variant ahead of the first request for it, so that request only
  # downloads it. A variant already recorded with its file is left alone.
  def prepare!(attachable, transformations)
    variant = attachable.variant(transformations)
    record = find_record(variant)
    return record if record&.image&.attached?

    discard!(record) if record
    process!(variant)
  end

  def process!(variant)
    blob = variant.blob
    variation = variant.variation
    image = transform_and_store!(blob, variation, filename: variant.filename.to_s)

    record = ActiveRecord::Base.connected_to(role: ActiveRecord.writing_role) do
      blob.variant_records.create_or_find_by!(variation_digest: variation.digest) do |new_record|
        new_record.image.attach(image)
      end
    end
    # A concurrent request recorded its own copy first; keep that one.
    image.purge unless record.image.blob == image
    record
  end

  def transform_and_store!(blob, variation, filename:)
    blob.open do |input|
      variation.transform(input) do |output|
        return StoredUpload.blob!(
          io: output, filename:, content_type: variation.content_type, service_name: blob.service.name
        )
      end
    end
  end

  def find_record(variant)
    variant.blob.variant_records.find_by(variation_digest: variant.variation.digest)
  end

  def download_record(record)
    image = record.image
    Download.new(data: image.download, content_type: image.content_type, key: image.key)
  end

  def discard!(record)
    ActiveRecord::Base.connected_to(role: ActiveRecord.writing_role) do
      image_blob = record.image.blob
      record.image.detach if record.image.attached?
      record.destroy!
      # The file is already gone; drop the blob row without a storage round trip.
      image_blob&.destroy!
    end
  rescue ActiveRecord::RecordNotDestroyed, ActiveRecord::RecordNotFound
    # Another request discarded it first.
  end

  private_class_method :process!, :transform_and_store!, :find_record, :download_record, :discard!
end
