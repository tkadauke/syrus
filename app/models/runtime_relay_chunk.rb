# Bounded, cursor-addressable tail of a session's byte/text channel. Chunks
# live in the database so a reader in any process can resume from a cursor.
class RuntimeRelayChunk < ApplicationRecord
  validates :session_ref, :seq, presence: true
end
