module Incidents
  class MediaFile
    LIMIT = 20.megabytes
    TYPES = {
      ".png" => "image/png", ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg", ".webp" => "image/webp",
      ".mp4" => "video/mp4", ".webm" => "video/webm", ".pdf" => "application/pdf",
      ".txt" => "text/plain", ".log" => "text/plain", ".csv" => "text/plain", ".json" => "text/plain"
    }.freeze

    attr_reader :name, :bytes, :type

    def initialize(filename, bytes)
      raise Decisions::Invalid unless filename.is_a?(String) && filename.bytesize.between?(1, 200) &&
        bytes.is_a?(String) && bytes.bytesize.between?(1, LIMIT)

      @name = ActiveStorage::Filename.new(SharedText.redact(filename)).sanitized
      @type = TYPES.fetch(File.extname(name).downcase) { raise Decisions::Invalid }
      @bytes = bytes.b
      if type == "text/plain"
        raise Decisions::Invalid if @bytes.include?("\0")

        text = @bytes.force_encoding("UTF-8")
        raise Decisions::Invalid unless text.valid_encoding?

        @bytes = SharedText.redact(text).b
        raise Decisions::Invalid if @bytes.bytesize > LIMIT
      else
        raise Decisions::Invalid unless Marcel::MimeType.for(StringIO.new(bytes)) == type

        self.class.thumbnail(@bytes) if type.start_with?("image/")
      end
    end

    # Stage outside the incident lock. A rejected or raced submission must
    # never purge the winning attachment.
    def stage
      begin
        blob = Syrus::Host::StoredUpload.blob!(io: StringIO.new(bytes), filename: name, content_type: type,
          identify: false, metadata: { analyzed: true })
      rescue StandardError
        raise Decisions::Invalid
      end
      yield blob
    ensure
      blob.purge if blob && !blob.attachments.exists?
    end

    # Never expose a variant URL or cache another copy outside the access check.
    def self.thumbnail(bytes)
      require "vips"
      image = Vips::Image.new_from_buffer(bytes, "", access: :sequential, fail_on: :error)
      raise Decisions::Invalid if image.width * image.height > 40_000_000

      image.thumbnail_image(480, height: 320, size: :down).write_to_buffer(".png", strip: true)
    rescue LoadError, StandardError
      raise Decisions::Invalid
    end
  end
end
