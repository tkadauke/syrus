module Ios
  module Simulator
    # Splits a concatenated-JPEG byte stream (what `idb video-stream --format
    # mjpeg` writes) into whole frames by SOI (FFD8) / EOI (FFD9) markers.
    # Feed arbitrary chunks; complete frames come back as they finish.
    #
    # Simulator frames carry no embedded thumbnails, so the first EOI after an
    # SOI ends the frame. Buffered bytes are capped so a stream that never
    # produces a marker cannot grow memory without bound.
    class MjpegSplitter
      SOI = "\xFF\xD8".b.freeze
      EOI = "\xFF\xD9".b.freeze
      MAX_FRAME_BYTES = 16 * 1024 * 1024

      def initialize(max_frame_bytes: MAX_FRAME_BYTES)
        @buffer = "".b
        @max = max_frame_bytes
      end

      def push(chunk)
        @buffer << chunk.b
        frames = []
        loop do
          start = @buffer.index(SOI)
          if start.nil?
            # Keep a trailing 0xFF: the SOI marker may be split across chunks.
            @buffer = @buffer.end_with?("\xFF".b) ? "\xFF".b : "".b
            break
          end
          @buffer.slice!(0, start) if start.positive?
          finish = @buffer.index(EOI, 2)
          if finish.nil?
            @buffer.clear if @buffer.bytesize > @max
            break
          end
          frames << @buffer.slice!(0, finish + 2)
        end
        frames
      end
    end
  end
end
