module Incidents
  class Upload < Syrus::Host::Record
    self.table_name = "incident_media"
    belongs_to :timeline_entry
    has_one_attached :file

    def metadata
      { id: id, filename: file.filename.to_s, content_type: file.content_type, byte_size: file.byte_size }
    end

    def redact!
      update!(fingerprint: nil)
      file.purge_later
    end
  end
end
