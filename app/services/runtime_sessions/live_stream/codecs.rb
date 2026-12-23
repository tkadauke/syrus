module RuntimeSessions
  module LiveStream
    # Maps the codec metadata of a media frame to an HTTP representation.
    #
    # Adding H.264 (or anything else) means registering one more codec class
    # here; the relay protocol, the Registry and the Body do not change. A codec
    # responds to:
    #   .names / .stream_kinds        what it serves
    #   #content_type                 response Content-Type
    #   #accepts?(frame_codec)        guards against a mid-stream codec change
    #   #encode(frame)                String for the wire, or nil to skip the frame
    #
    # MJPEG fits a plain <img> through multipart/x-mixed-replace. H.264 cannot
    # (browsers have no <img> for it): its codec would instead serve a binary
    # transport (a WebSocket or chunked response of Annex B / fMP4 access
    # units, using each frame's `key` flag to start decoders at an IDR frame)
    # for WebCodecs/MSE in the panel, or hand off to WebRTC. See
    # docs/engineering/architecture/runtime-relay.md.
    module Codecs
      class Mjpeg
        BOUNDARY = "syrusframe".freeze
        JPEG_MAGIC = "\xFF\xD8".b.freeze

        def self.names = %w[mjpeg jpeg]
        def self.stream_kinds = %w[mjpeg]

        def content_type = "multipart/x-mixed-replace; boundary=#{BOUNDARY}"
        def accepts?(codec) = self.class.names.include?(codec)

        def encode(frame)
          bytes = Base64.strict_decode64(frame["data"].to_s)
          return nil unless bytes.byteslice(0, 2) == JPEG_MAGIC

          "--#{BOUNDARY}\r\nContent-Type: image/jpeg\r\nContent-Length: #{bytes.bytesize}\r\n\r\n".b << bytes << "\r\n".b
        rescue ArgumentError
          nil
        end
      end

      REGISTRY = [ Mjpeg ].freeze

      module_function

      def for(codec_name)
        klass = REGISTRY.find { |candidate| candidate.names.include?(codec_name.to_s) }
        klass&.new
      end

      def stream_kind?(value)
        kinds = flatten(value)
        REGISTRY.any? { |klass| (klass.stream_kinds & kinds).any? }
      end

      def flatten(value)
        case value
        when String then [ value.downcase ]
        when Array then value.flat_map { |entry| flatten(entry) }
        when Hash then value.values.flat_map { |entry| flatten(entry) }
        else []
        end
      end
    end
  end
end
