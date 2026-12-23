# A fake live media source for RuntimeSessions::LiveStream specs: frames are
# preloaded, and an optional callback fires once they are exhausted (used to
# stop the runtime session so the stream ends).
module RuntimeLiveStreamFake
  JPEG = ("\xFF\xD8".b + "jpeg-bytes".b + "\xFF\xD9".b).freeze

  def self.frame(seq, codec: "mjpeg", key: true, bytes: JPEG)
    { "codec" => codec, "ts" => seq * 100, "seq" => seq, "key" => key, "data" => Base64.strict_encode64(bytes) }
  end

  class Subscription
    attr_reader :closed

    def initialize(frames, on_empty)
      @queue = Queue.new
      frames.each { |frame| @queue << frame }
      @on_empty = on_empty
      @closed = false
    end

    def push(frame) = @queue << frame

    def next_frame(timeout: nil)
      return @queue.pop(timeout: timeout) unless @queue.empty?

      @on_empty&.call
      @on_empty = nil
      @queue.pop(timeout: [ timeout.to_f, 0.05 ].min)
    end

    def close = @closed = true
  end

  class Source
    attr_reader :subscriptions
    attr_accessor :live

    def initialize(frames: [], key: "fake", on_empty: nil)
      @frames = frames
      @key = key
      @on_empty = on_empty
      @live = true
      @subscriptions = []
    end

    attr_reader :key

    def live? = @live

    def subscribe(capacity:)
      Subscription.new(@frames, @on_empty).tap { |sub| @subscriptions << sub }
    end
  end
end
