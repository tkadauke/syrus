require "rails_helper"

RSpec.describe RuntimeRelay::Protocol do
  def decode(hash) = described_class.decode(JSON.generate(hash))

  it "round-trips every channel" do
    request = described_class.decode(described_class.encode(:rpc, :request, id: "a1", handler: "ios", method: "tap",
      params: { x: 1 }, session: "s1", deadline_ms: 500))
    expect(request).to include("ch" => "rpc", "t" => "request", "id" => "a1", "params" => { "x" => 1 })

    media = described_class.decode(described_class.encode(:media, :frame, session: "s1", codec: "mjpeg", ts: 12, seq: 3,
      key: true, data: Base64.strict_encode64("jpegbytes")))
    expect(described_class.decode_payload(media)).to eq("jpegbytes")

    chunk = described_class.decode(described_class.encode(:bytes, :chunk, session: "s1", stream: "log", data: "hello\n"))
    expect(chunk).to include("data" => "hello\n")
    expect(described_class.decode(described_class.encode(:ctl, :hello, worker_key: "w1", handlers: [ "x" ]))).to include("worker_key" => "w1")
  end

  it "rejects malformed frames with Protocol::Error" do
    bad = [
      nil, 5, "", "not json", "[]", "null", "{}",
      JSON.generate("v" => 2, "ch" => "ctl", "t" => "ping"),
      JSON.generate("v" => 1, "ch" => "nope", "t" => "ping"),
      JSON.generate("v" => 1, "ch" => "ctl", "t" => "nope"),
      JSON.generate("v" => 1, "ch" => "rpc", "t" => "request", "id" => "a", "handler" => "h", "method" => "m", "deadline_ms" => 0),
      JSON.generate("v" => 1, "ch" => "rpc", "t" => "request", "id" => "bad id!", "handler" => "h", "method" => "m", "deadline_ms" => 5),
      JSON.generate("v" => 1, "ch" => "rpc", "t" => "request", "id" => "a", "handler" => "h", "method" => "m", "deadline_ms" => 5, "params" => []),
      JSON.generate("v" => 1, "ch" => "rpc", "t" => "response", "id" => "a", "ok" => false),
      JSON.generate("v" => 1, "ch" => "media", "t" => "frame", "session" => "s", "codec" => "MJPEG!", "ts" => 1, "seq" => 1, "key" => true, "data" => ""),
      JSON.generate("v" => 1, "ch" => "media", "t" => "frame", "session" => "s", "codec" => "mjpeg", "ts" => -1, "seq" => 1, "key" => true, "data" => ""),
      JSON.generate("v" => 1, "ch" => "media", "t" => "frame", "session" => "s", "codec" => "mjpeg", "ts" => 1, "seq" => 1, "key" => "yes", "data" => ""),
      JSON.generate("v" => 1, "ch" => "media", "t" => "frame", "session" => "s", "codec" => "mjpeg", "ts" => 1, "seq" => 1, "key" => true, "data" => "***"),
      JSON.generate("v" => 1, "ch" => "bytes", "t" => "chunk", "session" => "s", "encoding" => "utf16", "data" => "x"),
      JSON.generate("v" => 1, "ch" => "ctl", "t" => "hello", "worker_key" => "has space")
    ]
    bad.each do |raw|
      expect { described_class.decode(raw) }.to raise_error(RuntimeRelay::Protocol::Error), "expected #{raw.inspect} to be rejected"
    end
  end

  it "rejects oversize frames and payloads" do
    frame = described_class.encode(:ctl, :ping).ljust(RuntimeRelay::MAX_FRAME_BYTES)
    expect(described_class.decode(frame)).to include("t" => "ping")
    expect { described_class.decode(frame + " ") }.to raise_error(described_class::Error)
    big = Base64.strict_encode64("a" * (RuntimeRelay::MAX_MEDIA_PAYLOAD_BYTES + 10))
    expect {
      decode("v" => 1, "ch" => "media", "t" => "frame", "session" => "s", "codec" => "mjpeg", "ts" => 1, "seq" => 1, "key" => true, "data" => big)
    }.to raise_error(described_class::Error)
    expect {
      described_class.encode(:bytes, :chunk, session: "s", data: "a" * (RuntimeRelay::MAX_BYTES_PAYLOAD + 1))
    }.to raise_error(described_class::Error)
  end

  it "never raises anything but Protocol::Error on fuzzed input" do
    random = Random.new(42)
    valid = described_class.encode(:rpc, :request, id: "a", handler: "h", method: "m", deadline_ms: 100)
    300.times do
      mutated = valid.dup.bytes
      random.rand(1..4).times { mutated[random.rand(mutated.size)] = random.rand(256) }
      raw = mutated.pack("C*")
      begin
        described_class.decode(raw)
      rescue described_class::Error
        nil
      end
    end
    truncated = (1...valid.size).map { |n| valid[0, n] }
    truncated.each do |raw|
      expect { described_class.decode(raw) }.to raise_error(described_class::Error)
    end
  end
end
