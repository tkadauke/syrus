module Admin
  module Transcripts
    # Correlate across the whole capture before paging. Providers can emit
    # results without names, and a batch can put the result before the call.
    class PrivateTools
      def initialize
        @filter = ToolTranscriptFilter.new
        @references = []
      end

      def project(events)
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

      def track(event, index)
        if %i[tool_use tool_result].include?(event.kind)
          remember(index, event.data[:name], event.data[:id] || event.data[:tool_use_id])
        elsif event.kind == :other
          # Provider-specific lifecycle records may repeat a call's arguments.
          track_metadata(event.data, index)
        end
      end

      def private_indices
        @references.each_with_object(Set.new) do |(index, name, id), hidden|
          hidden.add(index) if @filter.omit?(name, id)
        end
      end

      private

      def remember(index, name, id)
        @filter.omit?(name, id)
        @references << [ index, name, id ]
      end

      def track_metadata(value, index)
        if value.is_a?(Array)
          value.each { |child| track_metadata(child, index) }
        elsif value.is_a?(Hash)
          invocation = value["invocation"] if value["invocation"].is_a?(Hash)
          name = value["tool_name"] || value["tool"] || invocation&.fetch("tool", nil) || value["name"]
          id = value["tool_use_id"] || value["call_id"] || value["invocation_id"]
          remember(index, name, id) if name.is_a?(String) || id.present?
          value.each_value { |child| track_metadata(child, index) }
        end
      end
    end
  end
end
