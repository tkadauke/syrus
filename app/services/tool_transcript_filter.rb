# Per invocation, so a provider that returns only a tool-use ID can still
# omit a private result without querying the transcript for every call.
class ToolTranscriptFilter
  def initialize
    @names = Syrus::PluginRegistry.private_transcript_tools
    @private_ids = Set.new
  end

  def omit?(name, id)
    return true if @private_ids.include?(id)
    return false if name.blank? || !@names.include?(McpToolUsageRecorder.normalize(name).tool_name)

    @private_ids.add(id) if id.present?
    true
  end
end
