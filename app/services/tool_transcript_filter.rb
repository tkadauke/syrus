# Per invocation, so a provider that returns only a tool-use ID can still
# omit a private result without querying the transcript for every call.
class ToolTranscriptFilter
  # Only a server-issued opaque reference may survive a private chat result.
  # It confers no access. The owning plugin authorizes each lookup afresh.
  def self.issue(chat_id, namespace, reference)
    encryptor.encrypt_and_sign([ namespace, reference ], purpose: "chat-card/#{chat_id}")
  end

  def self.resolve(chat_id, token)
    return unless token.is_a?(String) && token.bytesize.between?(1, 4096)

    encryptor.decrypt_and_verify(token, purpose: "chat-card/#{chat_id}")
  rescue ActiveSupport::MessageEncryptor::InvalidMessage
    nil
  end

  def self.encryptor
    @encryptor ||= ActiveSupport::MessageEncryptor.new(
      Rails.application.key_generator.generate_key("private-tool-card", 32), cipher: "aes-256-gcm", serializer: JSON, url_safe: true)
  end
  private_class_method :encryptor

  def chat_result(content, chat_id)
    value = content
    # Providers wrap MCP text blocks as a result object, an array, or raw JSON.
    5.times do
      if value.is_a?(String)
        break if value.bytesize > 256.kilobytes
        value = JSON.parse(value)
      elsif value.is_a?(Array)
        value = value.first
      elsif value.is_a?(Hash)
        value = value.stringify_keys
        token = value["private_card"]
        return JSON.generate(private_card: token) if self.class.resolve(chat_id, token)
        value = value["content"] || value["text"]
      else
        break
      end
    end
    ToolPayloadRedactor::REDACTED
  rescue JSON::ParserError
    ToolPayloadRedactor::REDACTED
  end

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
