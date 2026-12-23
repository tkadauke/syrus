module RuntimeRelay
  # Cursor-addressable tail of a session's byte/text channel (log lines, later
  # PTY bytes). Chunks are numbered per session; only the newest
  # BYTES_RETAINED_CHUNKS are kept, so a reader that falls behind skips ahead
  # (`truncated: true`) instead of the store growing without bound.
  module ByteChannel
    module_function

    def append(session_ref, data, stream: "log", encoding: "text")
      attempts = 0
      begin
        RuntimeRelayChunk.transaction do
          seq = RuntimeRelayChunk.where(session_ref: session_ref).maximum(:seq).to_i + 1
          chunk = RuntimeRelayChunk.create!(
            session_ref: session_ref, stream: stream, seq: seq, encoding: encoding, data: data, created_at: Time.current
          )
          RuntimeRelayChunk.where(session_ref: session_ref).where("seq <= ?", seq - BYTES_RETAINED_CHUNKS).delete_all
          chunk
        end
      rescue ActiveRecord::RecordNotUnique
        attempts += 1
        retry if attempts < 5
        raise
      end
    end

    # Returns { chunks:, cursor:, truncated: }. Pass `cursor` back to resume.
    def read(session_ref, cursor: 0, limit: 200)
      cursor = [ cursor.to_i, 0 ].max
      limit = limit.to_i.clamp(1, BYTES_RETAINED_CHUNKS)
      scope = RuntimeRelayChunk.where(session_ref: session_ref)
      chunks = scope.where("seq > ?", cursor).order(:seq).limit(limit).to_a
      oldest = scope.minimum(:seq)
      truncated = cursor.positive? && oldest && oldest > cursor + 1
      {
        chunks: chunks.map { |c| { seq: c.seq, stream: c.stream, encoding: c.encoding, data: c.data } },
        cursor: chunks.last&.seq || cursor,
        truncated: truncated ? true : false
      }
    end

    def clear(session_ref) = RuntimeRelayChunk.where(session_ref: session_ref).delete_all
  end
end
