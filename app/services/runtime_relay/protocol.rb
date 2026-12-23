require "json"
require "base64"

module RuntimeRelay
  # Versioned wire protocol. Every frame is one JSON object:
  #
  #   { "v": 1, "ch": "ctl" | "rpc" | "media" | "bytes", "t": <type>, ... }
  #
  # ctl    hello (daemon), welcome (hub), ping/pong, sessions, error, bye
  # rpc    request (hub), response (daemon), cancel (hub)
  # media  frame (daemon): session, codec, ts, seq, key, data (base64)
  # bytes  chunk (daemon): session, stream, encoding (text|base64), data
  #
  # Decoding is strict: unknown channels/types, wrong versions, oversize
  # frames, and missing or ill-typed fields raise Protocol::Error rather than
  # being passed on, so neither end ever acts on a half-understood frame.
  module Protocol
    class Error < RuntimeRelay::Error
      CODE = "protocol_error".freeze
    end

    CHANNELS = %w[ctl rpc media bytes].freeze
    TYPES = {
      "ctl" => %w[hello welcome ping pong sessions error bye],
      "rpc" => %w[request response cancel],
      "media" => %w[frame],
      "bytes" => %w[chunk]
    }.freeze

    ID_PATTERN = /\A[A-Za-z0-9_.:-]{1,64}\z/
    KEY_PATTERN = /\A[A-Za-z0-9_.-]{1,128}\z/
    CODEC_PATTERN = /\A[a-z0-9][a-z0-9._+-]{0,31}\z/
    ENCODINGS = %w[text base64].freeze

    module_function

    def encode(channel, type, **fields)
      frame = { "v" => PROTOCOL_VERSION, "ch" => channel.to_s, "t" => type.to_s }
      fields.each do |key, value|
        next if value.nil?

        frame[key.to_s] = value.is_a?(Hash) ? value.deep_stringify_keys : value
      end
      validate!(frame)
      json = JSON.generate(frame)
      raise Error, "frame exceeds #{MAX_FRAME_BYTES} bytes" if json.bytesize > MAX_FRAME_BYTES

      json
    end

    def decode(raw)
      raise Error, "frame is not a string" unless raw.is_a?(String)
      raise Error, "frame exceeds #{MAX_FRAME_BYTES} bytes" if raw.bytesize > MAX_FRAME_BYTES

      frame = begin
        JSON.parse(raw)
      rescue JSON::ParserError, EncodingError => e
        raise Error, "frame is not valid JSON: #{e.class}"
      end
      raise Error, "frame is not an object" unless frame.is_a?(Hash)

      validate!(frame)
      frame
    end

    def validate!(frame)
      raise Error, "unsupported protocol version #{frame['v'].inspect}" unless frame["v"] == PROTOCOL_VERSION

      channel = frame["ch"]
      raise Error, "unknown channel #{channel.inspect}" unless CHANNELS.include?(channel)

      type = frame["t"]
      raise Error, "unknown #{channel} frame type #{type.inspect}" unless TYPES.fetch(channel).include?(type)

      validator = "validate_#{channel}_#{type}"
      send(validator, frame) if respond_to?(validator, true)
      frame
    end

    def validate_ctl_hello(frame)
      require_key!(frame, "worker_key")
      raise Error, "hello.protocol must be an integer" unless frame.fetch("protocol", PROTOCOL_VERSION).is_a?(Integer)
      require_array!(frame, "handlers", allow_missing: true)
      require_array!(frame, "sessions", allow_missing: true)
      raise Error, "hello.capabilities must be an object" unless frame.fetch("capabilities", {}).is_a?(Hash)
    end

    def validate_ctl_sessions(frame)
      require_array!(frame, "sessions")
    end

    def validate_rpc_request(frame)
      require_id!(frame, "id")
      require_key!(frame, "handler")
      require_string!(frame, "method", max: 128)
      deadline = frame["deadline_ms"]
      unless deadline.is_a?(Integer) && deadline.positive? && deadline <= MAX_RPC_DEADLINE.in_milliseconds
        raise Error, "rpc request needs a deadline_ms between 1 and #{MAX_RPC_DEADLINE.in_milliseconds}"
      end
      raise Error, "rpc params must be an object" unless frame.fetch("params", {}).is_a?(Hash)
      raise Error, "rpc params too large" if JSON.generate(frame.fetch("params", {})).bytesize > MAX_RPC_PARAMS_BYTES
      require_string!(frame, "session", max: 255, allow_missing: true)
    end

    def validate_rpc_response(frame)
      require_id!(frame, "id")
      raise Error, "rpc response ok must be a boolean" unless [ true, false ].include?(frame["ok"])
      return if frame["ok"]

      error = frame["error"]
      raise Error, "failed rpc response needs an error object" unless error.is_a?(Hash)
      require_string!(error, "code", max: 64)
      require_string!(error, "message", max: 4096)
    end

    def validate_rpc_cancel(frame) = require_id!(frame, "id")

    def validate_media_frame(frame)
      require_string!(frame, "session", max: 255)
      raise Error, "media codec is invalid" unless frame["codec"].is_a?(String) && frame["codec"].match?(CODEC_PATTERN)
      raise Error, "media ts must be a non-negative integer" unless frame["ts"].is_a?(Integer) && frame["ts"] >= 0
      raise Error, "media seq must be a non-negative integer" unless frame["seq"].is_a?(Integer) && frame["seq"] >= 0
      raise Error, "media key must be a boolean" unless [ true, false ].include?(frame["key"])
      require_base64!(frame, "data", max_bytes: MAX_MEDIA_PAYLOAD_BYTES)
    end

    def validate_bytes_chunk(frame)
      require_string!(frame, "session", max: 255)
      raise Error, "bytes stream is invalid" unless frame.fetch("stream", "log").to_s.match?(/\A[a-z0-9_]{1,32}\z/)
      encoding = frame.fetch("encoding", "text")
      raise Error, "bytes encoding must be text or base64" unless ENCODINGS.include?(encoding)
      if encoding == "base64"
        require_base64!(frame, "data", max_bytes: MAX_BYTES_PAYLOAD)
      else
        require_string!(frame, "data", max: MAX_BYTES_PAYLOAD)
      end
    end

    def require_key!(frame, name)
      value = frame[name]
      raise Error, "#{name} is required" unless value.is_a?(String) && value.match?(KEY_PATTERN)
    end

    def require_id!(frame, name)
      value = frame[name]
      raise Error, "#{name} is required" unless value.is_a?(String) && value.match?(ID_PATTERN)
    end

    def require_string!(frame, name, max:, allow_missing: false)
      return if allow_missing && !frame.key?(name)

      value = frame[name]
      raise Error, "#{name} must be a string" unless value.is_a?(String)
      raise Error, "#{name} is too long" if value.bytesize > max
      raise Error, "#{name} must not be empty" if value.empty? && max <= 255
    end

    def require_array!(frame, name, allow_missing: false)
      return if allow_missing && !frame.key?(name)

      value = frame[name]
      raise Error, "#{name} must be an array of strings" unless value.is_a?(Array) && value.size <= 256 &&
        value.all? { |entry| entry.is_a?(String) && entry.bytesize <= 255 }
    end

    def require_base64!(frame, name, max_bytes:)
      value = frame[name]
      raise Error, "#{name} must be a base64 string" unless value.is_a?(String)
      raise Error, "#{name} is too large" if value.bytesize > (max_bytes * 4 / 3) + 4

      Base64.strict_decode64(value)
    rescue ArgumentError
      raise Error, "#{name} is not valid base64"
    end

    def decode_payload(frame) = Base64.strict_decode64(frame.fetch("data"))
  end
end
