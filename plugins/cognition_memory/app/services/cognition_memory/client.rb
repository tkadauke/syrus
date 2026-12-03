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
      raise MalformedResult, "Cognition returned an MCP error" if payload["error"].present?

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
  end
end
