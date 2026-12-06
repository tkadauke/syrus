require "net/http"

module CognitionMemory
  class Client
    ENDPOINT = URI("https://www.cognitionus.com/api/integrations/claude-code/mcp/v1")
    PROTOCOL_VERSION = "2025-06-18".freeze
    OPEN_TIMEOUT = 2
    READ_TIMEOUT = 5
    MAX_RESPONSE_BYTES = 64.kilobytes
    MAX_CONTENT_ITEMS = 100

    class Error < StandardError; end
    class AuthenticationError < Error; end
    class RateLimited < Error; end
    class Unavailable < Error; end
    class MalformedResult < Error; end
    class ToolError < Error; end

    Response = Data.define(:body, :headers) do
      def [](name) = headers[name.downcase]
    end

    class_attribute :http_factory, instance_writer: false,
      default: ->(uri) { Net::HTTP.new(uri.host, uri.port).tap { |http| http.use_ssl = uri.scheme == "https" } }

    def initialize(token:)
      @token = token.to_s
    end

    def assist(intent:)
      session_id = initialize_session
      response = request("tools/call", { name: "cognition_assist", arguments: { intent: intent.to_s } }, id: 2, session_id:)
      parse_assist(response)
    end

    def remember(text:, project_key: nil)
      arguments = { text: text.to_s }
      arguments[:project_key] = project_key.to_s if project_key.present?
      session_id = initialize_session
      response = request("tools/call", { name: "cognition_remember", arguments: }, id: 2, session_id:)
      parse_remember(response)
    end

    private

    attr_reader :token

    def initialize_session
      response = request("initialize", {
        protocolVersion: PROTOCOL_VERSION,
        capabilities: {},
        clientInfo: { name: "syrus-cognition-memory", version: Syrus::Host::PluginApi.default_version }
      }, id: 1)
      session_id = response.fetch(:session_id)
      notify("notifications/initialized", {}, session_id:)
      session_id
    end

    def request(method, params, id:, session_id: nil)
      response = post({ jsonrpc: "2.0", id:, method:, params: }, session_id:)
      payload = parse_payload(response.body)
      raise_rpc_error!(payload["error"]) if payload["error"].present?

      { payload:, session_id: response["Mcp-Session-Id"].presence || session_id }
    end

    def notify(method, params, session_id:)
      post({ jsonrpc: "2.0", method:, params: }, session_id:)
      nil
    end

    def post(payload, session_id: nil)
      request = Net::HTTP::Post.new(ENDPOINT)
      request["Authorization"] = "Bearer #{token}"
      request["Accept"] = "application/json, text/event-stream"
      request["Content-Type"] = "application/json"
      request["Mcp-Session-Id"] = session_id if session_id.present?
      request.body = JSON.generate(payload)
      http = http_factory.call(ENDPOINT)
      http.open_timeout = OPEN_TIMEOUT
      http.read_timeout = READ_TIMEOUT
      http.start do |connection|
        connection.request(request) do |response|
          raise_for_status!(response)
          reject_oversized_content_length!(response)
          body = String.new
          response.read_body do |chunk|
            raise MalformedResult, "Cognition response exceeded the size limit" if body.bytesize + chunk.bytesize > MAX_RESPONSE_BYTES

            body << chunk
          end
          return Response.new(body:, headers: response.each_header.to_h)
        end
      end
    rescue AuthenticationError, RateLimited, MalformedResult
      raise
    rescue Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError
      raise Unavailable, "Cognition is temporarily unavailable"
    end

    def raise_for_status!(response)
      code = response.code.to_i
      return if code.between?(200, 299)
      raise AuthenticationError, "Cognition account authorization is invalid or revoked" if [ 401, 403 ].include?(code)
      raise RateLimited, "Cognition rate limit was reached" if code == 429
      raise Unavailable, "Cognition is temporarily unavailable"
    end

    def reject_oversized_content_length!(response)
      length = Integer(response["Content-Length"], exception: false)
      raise MalformedResult, "Cognition response exceeded the size limit" if length && length > MAX_RESPONSE_BYTES
    end

    def parse_payload(body)
      value = body.to_s
      if value.lstrip.start_with?("data:") || value.include?("\ndata:")
        value = value.lines.filter_map { |line| line.delete_prefix("data:").strip.presence }.last.to_s
      end
      JSON.parse(value).tap { |payload| raise MalformedResult, "Cognition returned an invalid MCP result" unless payload.is_a?(Hash) }
    rescue JSON::ParserError
      raise MalformedResult, "Cognition returned an invalid MCP result"
    end

    def parse_assist(response)
      structured = response.dig(:payload, "result", "structuredContent")
      return structured if structured.is_a?(Hash)

      content = response.dig(:payload, "result", "content")
      raise MalformedResult, "Cognition returned an invalid assist result" unless content.is_a?(Array)

      text = String.new
      content.first(MAX_CONTENT_ITEMS).each do |item|
        next unless item.is_a?(Hash) && item["type"] == "text"

        value = item["text"].to_s
        separator = text.empty? ? "" : "\n"
        if text.bytesize + separator.bytesize + value.bytesize > MAX_RESPONSE_BYTES
          raise MalformedResult, "Cognition returned an oversized assist result"
        end
        text << separator << value
      end
      parsed = JSON.parse(text)
      raise MalformedResult, "Cognition returned an invalid assist result" unless parsed.is_a?(Hash)
      parsed
    rescue JSON::ParserError
      raise MalformedResult, "Cognition returned an invalid assist result"
    end

    def parse_remember(response)
      result = response.dig(:payload, "result")
      raise MalformedResult, "Cognition returned an invalid remember result" unless result.is_a?(Hash)

      if result["isError"]
        message = bounded_text_content(result["content"], error_message: "Cognition rejected the memory write")
        raise ToolError, safe_tool_error(message)
      end

      structured = result["structuredContent"]
      value = if structured.is_a?(Hash)
        structured
      else
        text = bounded_text_content(result["content"], error_message: "Cognition returned an invalid remember result")
        begin
          parsed = JSON.parse(text)
          parsed.is_a?(Hash) ? parsed : { "message" => text }
        rescue JSON::ParserError
          { "message" => text }
        end
      end
      normalize_remember(value)
    end

    def bounded_text_content(content, error_message:)
      raise MalformedResult, error_message unless content.is_a?(Array) && content.length <= MAX_CONTENT_ITEMS

      text = String.new
      content.each do |item|
        next unless item.is_a?(Hash) && item["type"] == "text"

        value = item["text"].to_s
        separator = text.empty? ? "" : "\n"
        raise MalformedResult, "Cognition returned an oversized remember result" if text.bytesize + separator.bytesize + value.bytesize > MAX_RESPONSE_BYTES

        text << separator << value
      end
      raise MalformedResult, error_message if text.blank?

      text
    end

    NEGATION = /\b(?:not|never|no|nothing|unable|cannot|failed|fails|error)\b|n't\b/

    def normalize_remember(value)
      source = value.stringify_keys
      status = source["status"].to_s.downcase
      status = "saved" if %w[success succeeded complete completed confirmed].include?(status)
      status = "pending_confirmation" if %w[pending pending_approval requires_confirmation].include?(status)
      status = "drafted" if status == "draft"
      status = "rejected" if %w[declined denied failed].include?(status)
      status = "pending_confirmation" if source["requires_confirmation"] == true
      status = "drafted" if source["draft"] == true && status.blank?
      status = "saved" if source["saved"] == true && status.blank?
      status = "rejected" if source["rejected"] == true && status.blank?
      if status.blank?
        message = source["message"].to_s.downcase
        status = if message.match?(/confirm|approval|approve/)
          "pending_confirmation"
        elsif message.match?(/draft/)
          "drafted"
        elsif message.match?(/reject|declin|not saved|not stored/)
          "rejected"
        elsif message.match?(NEGATION)
          # "could not be saved", "was never stored": a negated message is
          # never read as a save; the tool then reports it as unverified.
          "unknown"
        elsif message.match?(/saved|stored|remembered|created/)
          "saved"
        else
          "unknown"
        end
      end
      status = "unknown" unless %w[saved drafted rejected pending_confirmation unknown].include?(status)

      { "status" => status, "message" => source["message"].to_s.safe_byteslice(0, 2.kilobytes).presence }.compact
    end

    def raise_rpc_error!(error)
      raise MalformedResult, "Cognition returned an invalid MCP error" unless error.is_a?(Hash)

      code = error["code"].to_i
      message = error["message"].to_s.downcase
      raise AuthenticationError, "Cognition account authorization is invalid or revoked" if code.in?([ 401, 403, -32001 ]) || message.match?(/unauthor|forbidden|revok|credential/)
      raise RateLimited, "Cognition rate limit was reached" if code.in?([ 429, -32029 ]) || message.match?(/rate.?limit|too many/)
      raise Unavailable, "Cognition is temporarily unavailable" if code.in?([ -32603, -32000 ]) || message.match?(/timeout|temporar|unavailable/)

      raise ToolError, "Cognition declined the memory write"
    end

    def safe_tool_error(message)
      value = message.to_s.downcase
      return "Cognition requires confirmation before saving this memory" if value.match?(/confirm|approval|approve/)
      return "Cognition declined the memory write" if value.match?(/reject|declin|denied|not saved/)

      "Cognition could not save the memory"
    end
  end
end
