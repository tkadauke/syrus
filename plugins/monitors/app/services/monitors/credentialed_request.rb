require "net/http"
require "uri"

module Monitors
  # Performs one HTTP request that carries a leased credential. It runs inside
  # the credential's broker lease (see RunnerApi#credentialed_request), so the
  # credential is used only while the lease is active. Redirects are never
  # followed. Transport failures come back as structured values, classified here
  # from the exception class alone.
  class CredentialedRequest
    BODY_LIMIT_BYTES = 4 * 1024 * 1024
    MAX_TIMEOUT_SECONDS = 60
    NO_BODY_METHODS = %w[GET HEAD].freeze

    def self.host_key(uri)
      default = uri.port == uri.default_port
      default ? uri.host.to_s.downcase : "#{uri.host.to_s.downcase}:#{uri.port}"
    end

    # => the parsed URI, or nil when the scheme is not http(s) or the host is
    # not on the target's allow-list.
    def self.allowed_uri(url, allowed_hosts)
      uri = URI.parse(url.to_s)
      return nil unless uri.is_a?(URI::HTTP) && uri.host
      return nil unless Array(allowed_hosts).map { |host| host.to_s.downcase }.include?(host_key(uri))

      uri
    rescue URI::InvalidURIError
      nil
    end

    def initialize(uri:, method:, headers:, body:, timeout_ms:)
      @uri = uri
      @method = method.to_s.upcase
      @headers = headers
      @body = body
      @timeout = [ [ timeout_ms.to_f / 1000, 0.001 ].max, MAX_TIMEOUT_SECONDS ].min
    end

    # A copy that also sends the given headers; they win over the request's own.
    def with_headers(extra)
      self.class.new(uri: @uri, method: @method, headers: @headers.merge(extra), body: @body, timeout_ms: @timeout * 1000)
    end

    # => { status:, headers:, body: } or { transport_error: { kind:, error_class: } }
    def call
      http = Net::HTTP.new(@uri.host, @uri.port)
      http.use_ssl = @uri.scheme == "https"
      http.open_timeout = http.read_timeout = http.write_timeout = @timeout
      http.start { |connection| perform(connection) }
    rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout
      { transport_error: { kind: "timeout" } }
    rescue StandardError => error
      { transport_error: { kind: "unreachable", error_class: error.class.name } }
    end

    private

    def perform(connection)
      request = Net::HTTPGenericRequest.new(@method, !NO_BODY_METHODS.include?(@method), @method != "HEAD", @uri.request_uri)
      @headers.each { |name, value| request[name.to_s] = value.to_s }
      request.body = @body.to_s if @body && !NO_BODY_METHODS.include?(@method)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout
      connection.request(request) do |response|
        body = +""
        response.read_body do |chunk|
          body << chunk
          raise Net::ReadTimeout if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          break if body.bytesize >= BODY_LIMIT_BYTES
        end
        return {
          status: response.code.to_i,
          headers: response.each_header.to_h { |name, value| [ name.downcase, value ] },
          body: body.byteslice(0, BODY_LIMIT_BYTES).to_s.scrub
        }
      end
    end
  end
end
