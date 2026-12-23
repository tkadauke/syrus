require "net/http"
require "base64"

class PreviewSession
  module Broker
    # Performs one outbound request on behalf of an interactive preview, from
    # the Syrus server, after a grant was checked. The page never connects
    # itself (its CSP forbids it); it asks trusted chrome, which asks here.
    #
    # The request is built from scratch: no Syrus cookie, Authorization or
    # browser credential can ride along because none of it ever reaches this
    # object, and the few header names that could carry ambient authority are
    # dropped even if the page sets them. The connection is pinned to an
    # address vetted by NetworkGuard (so DNS cannot change between check and
    # connect), every redirect hop is vetted again, and the response is capped
    # and reduced to a short allow-list of headers.
    class Fetch
      class Failure < StandardError
        attr_reader :code

        def initialize(code)
          @code = code
          super(code.to_s)
        end
      end

      Result = Struct.new(:status, :headers, :body, :url, keyword_init: true)

      MAX_RESPONSE_BYTES = 5.megabytes
      MAX_REQUEST_BYTES = 1.megabyte
      MAX_REDIRECTS = 3
      OPEN_TIMEOUT = 5
      READ_TIMEOUT = 10
      REDIRECT_STATUSES = [ 301, 302, 303, 307, 308 ].freeze

      HTTP_METHODS = {
        "GET" => Net::HTTP::Get, "HEAD" => Net::HTTP::Head, "POST" => Net::HTTP::Post,
        "PUT" => Net::HTTP::Put, "PATCH" => Net::HTTP::Patch, "DELETE" => Net::HTTP::Delete
      }.freeze

      # Headers that carry or imply ambient authority, or that the transport
      # owns. Dropped silently from whatever the page asked to send.
      STRIPPED_REQUEST_HEADERS = %w[
        cookie cookie2 authorization proxy-authorization host origin referer
        x-csrf-token x-xsrf-token x-forwarded-for x-forwarded-host x-forwarded-proto
        x-real-ip forwarded content-length connection transfer-encoding upgrade te
        accept-encoding
      ].freeze
      HEADER_NAME = /\A[a-z0-9\-]{1,64}\z/i

      ALLOWED_RESPONSE_HEADERS = %w[
        content-type content-language content-length etag last-modified cache-control expires
      ].freeze

      # authorize_origin: called with the target origin for a redirect that
      # leaves the origin the grant was for; returns true only when that origin
      # is itself already authorized for the effective method (which a
      # 301/302/303 may have rewritten from POST to GET): called as (origin, method).
      def initialize(method:, url:, headers: {}, body: nil, authorize_origin: ->(_origin, _method) { false })
        @method = method.to_s.upcase
        @url = url
        @headers = headers.to_h
        @body = body
        @authorize_origin = authorize_origin
      end

      def call
        raise Failure, :method_not_allowed unless HTTP_METHODS.key?(@method)

        body = decode_body
        method = @method
        url = @url
        first_origin = nil

        (MAX_REDIRECTS + 1).times do
          destination = NetworkGuard.resolve!(url)
          first_origin ||= destination.origin
          if destination.origin != first_origin && !@authorize_origin.call(destination.origin, method)
            raise Failure, :redirect_not_granted
          end

          status, response_headers, response_body = perform(destination, method, body)
          unless REDIRECT_STATUSES.include?(status)
            return Result.new(status: status, headers: sanitize_response_headers(response_headers), body: response_body, url: url)
          end

          location = response_headers["location"].to_s
          raise Failure, :bad_redirect if location.blank?

          url = URI.join(url, location).to_s
          # 301/302/303 turn a write into a body-less GET, as browsers do.
          if status == 303 || (%w[ POST ].include?(method) && [ 301, 302 ].include?(status))
            method = "GET"
            body = nil
          end
        end
        raise Failure, :too_many_redirects
      rescue NetworkGuard::Forbidden => e
        raise Failure, e.code
      rescue URI::InvalidURIError
        raise Failure, :bad_redirect
      end

      private

      def decode_body
        return nil if @body.blank?

        bytes = Base64.strict_decode64(@body.to_s)
        raise Failure, :request_too_large if bytes.bytesize > MAX_REQUEST_BYTES

        bytes
      rescue ArgumentError
        raise Failure, :bad_body
      end

      def perform(destination, method, body)
        uri = destination.uri
        request = HTTP_METHODS.fetch(method).new(uri.request_uri)
        apply_headers(request)
        request["User-Agent"] = "Syrus-Preview-Broker"
        request.body = body if body

        http = Net::HTTP.new(uri.hostname, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.ipaddr = destination.addresses.first.to_s
        http.open_timeout = OPEN_TIMEOUT
        http.read_timeout = READ_TIMEOUT
        http.write_timeout = READ_TIMEOUT

        http.start do |connection|
          connection.request(request) do |response|
            declared = response["content-length"].to_i
            raise Failure, :response_too_large if declared > MAX_RESPONSE_BYTES

            buffer = "".b
            response.read_body do |chunk|
              buffer << chunk
              raise Failure, :response_too_large if buffer.bytesize > MAX_RESPONSE_BYTES
            end
            return [ response.code.to_i, response.each_header.to_h, buffer ]
          end
        end
      rescue Failure
        raise
      rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout
        raise Failure, :timeout
      rescue SocketError, SystemCallError, OpenSSL::SSL::SSLError, EOFError, Net::HTTPBadResponse
        raise Failure, :connection_failed
      end

      def apply_headers(request)
        @headers.each do |name, value|
          name = name.to_s.downcase
          next unless name.match?(HEADER_NAME)
          next if STRIPPED_REQUEST_HEADERS.include?(name) || name.start_with?("sec-", "proxy-")

          value = value.to_s
          next if value.match?(/[\r\n\0]/)

          request[name] = value
        end
      end

      def sanitize_response_headers(headers)
        headers.slice(*ALLOWED_RESPONSE_HEADERS)
      end
    end
  end
end
