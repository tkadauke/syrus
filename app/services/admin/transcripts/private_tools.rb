module Admin
  module Transcripts
    # Correlate across the whole capture before paging. Providers can emit
    # results without names, and a batch can put the result before the call.
    class PrivateTools
      def initialize
        @filter = ToolTranscriptFilter.new
        @references = []
      end

      def project(transcript)
        # Seed private IDs even when an optional provider adapter is absent
        # or discards the call. Only projected events have viewer indices.
        events = transcript.events(on_record: ->(record) { track_metadata(record, nil) }).to_a
        events.each_with_index { |event, index| track(event, index) }
        hidden = private_indices
        events.each_with_index.map do |event, index|
          next event unless hidden.include?(index)

          data = event.data.slice(:id, :name, :tool_use_id, :error, :sidechain, :parent_tool_use_id)
          data[:input] = {} if event.kind == :tool_use
          data[:content] = ToolPayloadRedactor::REDACTED if event.kind == :tool_result
          event.with(data: data)
        end
      end

      def track_line(line, index)
        transcript = ClaudeTranscript.new(line)
        decoded = false
        scan = lambda do |record|
          decoded = true
          track_metadata(record, index)
        end
        transcript.events(on_record: scan) { |event| track(event, index) }
        decoded
      end

      def private_indices
        @references.each_with_object(Set.new) do |(index, name, id), hidden|
          hidden.add(index) if @filter.omit?(name, id)
        end
      end

      private

      def track(event, index)
        if %i[tool_use tool_result].include?(event.kind)
          remember(index, event.data[:name], event.data[:id] || event.data[:tool_use_id])
        elsif event.kind == :other
          # Provider-specific lifecycle records may repeat a call's arguments.
          track_metadata(event.data, index)
        end
      end

      def remember(index, name, id)
        @filter.omit?(name, id)
        @references << [ index, name, id ] unless index.nil?
      end

      def track_metadata(value, index)
        if value.is_a?(Array)
          value.each { |child| track_metadata(child, index) }
        elsif value.is_a?(Hash)
          names = tool_names(value)
          ids = tool_ids(value)
          if names.empty?
            ids.each { |id| remember(index, nil, id) } unless index.nil?
          else
            ids << nil if ids.empty?
            names.each { |name| ids.each { |id| remember(index, name, id) } }
          end
          value.each_value { |child| track_metadata(child, index) }
        end
      end

      # Keep all aliases. A provider can supply a message ID alongside a
      # call ID, or nest the tool name separately from the correlation ID.
      def tool_ids(record)
        ids = record.values_at("tool_use_id", "call_id", "invocation_id", "id")
        ids << record["idempotency_key"].to_s.delete_prefix("tool:") if record.key?("idempotency_key")
        ids.select(&:present?)
      end

      def tool_names(record)
        names = record.values_at("tool_name", "tool", "name")
        names << record.dig("invocation", "tool") if record["invocation"].is_a?(Hash)
        names << record.dig("correlation_facts", "tool_name") if record["correlation_facts"].is_a?(Hash)
        operation = record["operation"]
        names << operation.delete_prefix("tool:") if operation.is_a?(String) && operation.start_with?("tool:")
        names.grep(String).map { |name| name.sub(%r{\Amcp\(.+?/(.+?)\)\z}, '\1') }
      end
    end
  end
end
