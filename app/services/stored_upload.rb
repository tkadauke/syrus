# Stores bytes in Active Storage before any database row refers to them.
#
# Active Storage's own entry points record first and upload second:
# `attach(io:)` and `attach(uploaded_file)` commit the attachment and upload
# in an after-commit callback, and `Blob.create_and_upload!` saves the blob
# row before uploading. When storage fails mid-write, those leave rows that
# point at a file that never arrived, and serving them fails. Here the upload
# runs first and the blob row is saved only once the bytes are stored, so a
# storage failure raises before anything is recorded. Attach the returned
# blob: `record.file.attach(StoredUpload.blob!(io:, filename:))`.
#
# spec/architecture/upload_first_spec.rb keeps every upload on this path.
module StoredUpload
  module_function

  def blob!(io:, filename:, content_type: nil, metadata: nil, identify: true, key: nil, service_name: nil)
    blob = ActiveStorage::Blob.build_after_unfurling(
      key:, io:, filename:, content_type:, metadata:, identify:, service_name:
    )
    store_blob!(blob, io)
  end

  def store_blob!(blob, io)
    io.rewind if io.respond_to?(:rewind)
    blob.upload_without_unfurling(io)
    blob.save!
    blob
  end

  private_class_method :store_blob!

  def save_document(document, upload)
    save_document_io(document, io: upload.tempfile, filename: upload.original_filename, content_type: upload.content_type)
  end

  def save_document!(document, io:, filename:, content_type:, identify: true)
    return true if save_document_io(document, io:, filename:, content_type:, identify:)

    raise ActiveRecord::RecordInvalid, document
  end

  # Validate a new document against the identified, unsaved blob. A later
  # rejection (for example another attachment taking the last slot) must
  # roll back only this file, even in a partially successful batch.
  def save_document_io(document, io:, filename:, content_type:, identify: true)
    blob = ActiveStorage::Blob.build_after_unfurling(io:, filename:, content_type:, identify:)
    document.file = blob
    return false unless document.valid?

    Document.transaction(requires_new: true) do |transaction|
      transaction.after_rollback { blob.delete }
      store_blob!(blob, io)
      raise ActiveRecord::Rollback unless document.save

      true
    end
  end

  private_class_method :save_document_io

  # An uploaded request file (ActionDispatch::Http::UploadedFile).
  def from_upload!(upload, filename: nil, content_type: nil, **)
    blob!(
      io: upload.respond_to?(:tempfile) ? upload.tempfile : upload,
      filename: filename || upload.original_filename,
      content_type: content_type || upload.content_type,
      **
    )
  end
end
