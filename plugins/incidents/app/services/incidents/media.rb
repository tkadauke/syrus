module Incidents
  class Media < Timeline
    CHUNK = 48.kilobytes

    def list(before: nil)
      raise Decisions::Invalid unless before.nil? || before.is_a?(Integer) && before.positive?

      rows = uploads.preload(:timeline_entry, file_attachment: :blob).order(id: :desc)
      rows = rows.where(id: ...before) if before
      page = rows.limit(TimelinePage::LIMIT + 1).to_a
      cursor = page[TimelinePage::LIMIT - 1].id if page.size > TimelinePage::LIMIT
      { items: page.first(TimelinePage::LIMIT).map { |upload| describe(upload) }, next_before: cursor, readers: @policy.audience.last.size }
    end

    def find(id)
      raise Decisions::Invalid unless id.is_a?(Integer) && id.positive?

      uploads.find(id)
    end

    def read(media_id:, offset: 0)
      upload = find(media_id)
      blob = upload.file.blob
      raise Decisions::Invalid unless offset.is_a?(Integer) && offset.between?(0, blob.byte_size - 1)

      finish = [ offset + CHUNK, blob.byte_size ].min
      describe(upload).merge(data_base64: Base64.strict_encode64(blob.download_chunk(offset...finish)),
        next_offset: finish < blob.byte_size ? finish : nil)
    end

    def attach(filename:, data_base64:, **args)
      raise Decisions::Invalid unless data_base64.is_a?(String) && data_base64.bytesize <= 4 * ((MediaFile::LIMIT + 2) / 3)

      publish_file(MediaFile.new(filename, Base64.strict_decode64(data_base64)), **args)
    rescue ArgumentError
      raise Decisions::Invalid
    end

    def publish_file(file, body:, idempotency_key:, parent_id: nil, response_revision: nil)
      authorize_agent_write! if @agent
      raise Decisions::Invalid unless idempotency_key.is_a?(String) && idempotency_key.present? && idempotency_key.bytesize <= 200

      caption = clean(body)
      key = Digest::SHA256.hexdigest([ @incident.id, @actor, idempotency_key ].to_json)
      fingerprint = Digest::SHA256.hexdigest([ file.name, Digest::SHA256.hexdigest(file.bytes), caption, parent_id ].to_json)
      # Avoid a second storage write after a lost response. The locked lookup
      # also handles two first attempts finishing storage at the same time.
      prior = Upload.find_by(upload_key: key)
      return receipt(prior, fingerprint) if prior

      file.stage do |blob|
        with_write_access(response_revision) do
          upload = Upload.lock.find_by(upload_key: key)
          unless upload
            entry = comment!(body: body, parent_id: parent_id)
            upload = Upload.create!(timeline_entry: entry, upload_key: key, fingerprint: fingerprint, file: blob)
          end
          receipt(upload, fingerprint)
        end
      end
    end

    private

    def receipt(upload, fingerprint)
      raise Decisions::Conflict unless upload.fingerprint == fingerprint

      { media_id: upload.id, entry_id: upload.timeline_entry_id }
    end

    def uploads
      Upload.joins(:timeline_entry).merge(entries.where.not(body: nil))
    end

    def describe(upload)
      entry = upload.timeline_entry
      entry.slice(*TimelinePage::ACTOR).symbolize_keys.merge(upload.metadata).merge(
        caption: SharedText.redact(entry.body), entry_id: entry.id, recorded_at: entry.created_at)
    end
  end
end
