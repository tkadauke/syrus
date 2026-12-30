module Admin
  module Transcripts
    class RawStream
      CHUNK_BYTES = 64.kilobytes
      MARKER = %({"type":"redacted"}\n).freeze

      def initialize(provider_session_id)
        @provider_session_id = provider_session_id
      end

      def bytesize
        prepare
        @bytesize
      end

      def each
        return enum_for(:each) unless block_given?

        prepare
        if @withheld
          yield MARKER
          return
        end

        line_number = 0
        each_chunk do |chunk|
          if @hidden.empty?
            yield chunk.force_encoding(Encoding::UTF_8)
            next
          end

          chunk.each_line do |part|
            complete = part.end_with?("\n")
            if @hidden.include?(line_number)
              yield MARKER if complete
            else
              yield part.force_encoding(Encoding::UTF_8)
            end
            line_number += 1 if complete
          end
        end
        yield MARKER if @hidden.include?(line_number)
      end

      private

      # Don't rewrite the resume file. Index only record numbers, sizes and
      # call IDs. Drop a whole private record because provider-specific fields
      # outside the parsed event may duplicate its payload.
      def prepare
        return if @hidden

        @hidden = Set.new
        unless may_contain_private_tools?
          @bytesize = select_value("LENGTH(HEX(transcript_jsonl))").to_i / 2
          return
        end

        privacy = PrivateTools.new
        @bytesize = 0
        sizes = []
        each_record.with_index do |record, index|
          sizes << record.bytesize
          @bytesize += record.bytesize
          next if record.blank?

          # Multi-line exports and broken records cannot safely be separated
          # into independently downloadable JSONL records.
          events = ClaudeTranscript.new(record).events.to_a
          JSON.parse(record) if events.empty?
          events.each { |event| privacy.track(event, index) }
        end
        return if @withheld

        @hidden = privacy.private_indices
        @hidden.each { |index| @bytesize += MARKER.bytesize - sizes.fetch(index) }
      rescue JSON::ParserError
        withhold
      end

      # Avoid parsing ordinary downloads. ASCII tool names may also be
      # encoded as JSON Unicode escapes, even inside an exported envelope.
      def may_contain_private_tools?
        names = Syrus::PluginRegistry.private_transcript_tools
        return false if names.empty?

        connection = ProviderSession.connection
        terms = [ *names, "\\u00" ].map { |name| "INSTR(transcript_jsonl, #{connection.quote(name)}) > 0" }
        select_value("CASE WHEN #{terms.join(' OR ')} THEN 1 ELSE 0 END").to_i == 1
      end

      def withhold
        @withheld = true
        @bytesize = MARKER.bytesize
      end

      def each_record
        return enum_for(:each_record) unless block_given?

        record = +"".b
        each_chunk do |chunk|
          chunk.each_line do |part|
            if record.bytesize + part.bytesize > AgentInvocation::MAX_EVENT_BYTES
              withhold
              return
            end
            record << part
            next unless part.end_with?("\n")

            yield record.force_encoding(Encoding::UTF_8)
            record = +"".b
          end
        end
        yield record.force_encoding(Encoding::UTF_8) unless record.empty?
      end

      def each_chunk
        offset = 1
        loop do
          hex_chunk = select_value("SUBSTRING(HEX(transcript_jsonl), #{(offset - 1) * 2 + 1}, #{CHUNK_BYTES * 2})")
          break if hex_chunk.blank?

          chunk = [ hex_chunk ].pack("H*")
          yield chunk
          offset += chunk.bytesize
        end
      end

      def select_value(expression)
        connection = ProviderSession.connection
        id = connection.quote(@provider_session_id)
        connection.select_value("SELECT #{expression} FROM provider_sessions WHERE id = #{id}")
      end
    end
  end
end
