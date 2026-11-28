# Text from a child process, made safe to keep.
#
# Pipes and log files hand Ruby raw bytes: read_nonblock and a sized
# File#read return ASCII-8BIT strings, and appending one to an empty
# String (`+"" << chunk`) makes the accumulator ASCII-8BIT too. Such a string
# cannot go into a JSON attribute -- serializing it raises
# JSON::GeneratorError ("\xE2" from ASCII-8BIT to UTF-8) the first time
# Rails checks the record for changes -- and transcoding it with
# String#encode turns every multibyte character into replacement marks,
# because ASCII-8BIT has no characters above 0x7F to transcode.
#
# Process output is UTF-8 in practice, so the bytes are reinterpreted as
# UTF-8 and only the sequences that are not valid UTF-8 (a character cut at a
# chunk or tail boundary, genuinely binary output) are replaced. Decode a
# captured stream once it is complete, not per chunk: a chunk boundary can
# fall inside a character.
module ProcessOutput
  REPLACEMENT = "�".freeze

  module_function

  # +text+ as a valid UTF-8 String. Always returns a new String.
  def utf8(text, replace: REPLACEMENT)
    string = text.to_s
    case string.encoding
    when Encoding::UTF_8, Encoding::ASCII_8BIT, Encoding::US_ASCII
      string.dup.force_encoding(Encoding::UTF_8).scrub(replace)
    else
      string.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: replace)
    end
  end

  # The last +bytes+ bytes of +text+, decoded as above. A character the cut
  # lands inside is dropped rather than replaced.
  def tail(text, bytes)
    string = text.to_s
    return utf8(string) if string.bytesize <= bytes

    utf8(drop_partial_character(string.byteslice(-bytes, bytes).b))
  end

  # Appends +chunk+ to the rolling tail buffer +buffer+ and keeps only its
  # last +max_bytes+ bytes. The buffer holds raw bytes (it is ASCII-8BIT
  # after this call), so a character split across two chunks is rejoined;
  # decode it with utf8 once the stream is complete.
  def append_tail(buffer, chunk, max_bytes)
    buffer.force_encoding(Encoding::BINARY) << chunk.to_s.b
    buffer.replace(drop_partial_character(buffer.byteslice(-max_bytes, max_bytes))) if buffer.bytesize > max_bytes
    buffer
  end

  # A cut from the front can land inside a UTF-8 character; its remaining
  # continuation bytes (at most three) would only decode to replacement marks.
  def drop_partial_character(bytes)
    3.times do
      break unless bytes.bytesize.positive? && (bytes.getbyte(0) & 0xC0) == 0x80

      bytes = bytes.byteslice(1..)
    end
    bytes
  end
end
