require "json"
require "net/http"
require "uri"

module Monitors
  # Reads the revision a target is deployed at, from its revision source: an
  # HTTP request plus a JSON path into the response. The answer is a Result
  # carrying the revision as a string, or a typed `revision_unreadable`
  # refusal whose `reason` names the stage that failed. Nothing is decided
  # from a message.
  #
  # The request goes only to a host on the target's allow-list, with the
  # credential the source names, and is cut short by short timeouts: it runs
  # on the scheduler tick and at the start of every run.
  class RevisionReader
    TIMEOUT_SECONDS = 5
    MAX_BODY_BYTES = 256 * 1024
    SEGMENT = /\A(?:\.([A-Za-z_][A-Za-z0-9_-]*)|\[(\d+)\]|\['([^']+)'\])/

    def initialize(http: Net::HTTP)
      @http = http
    end

    def call(target)
      source = target.revision_source
      return Result.refused(Refusal.new(:revision_source_missing)) if source.blank?

      uri = request_uri(target, source)
      return unreadable(:url_invalid) unless uri
      return unreadable(:host_not_allowed) unless target.host_allowed?(host_key(uri))

      headers = request_headers(target, source)
      return unreadable(:credential_unresolved) if headers.nil?

      fetch(uri, source["method"].to_s.upcase, headers, source["json_path"])
    end

    private

    def unreadable(reason) = Result.refused(Refusal.new(:revision_unreadable, reason: reason.to_s))

    def request_uri(target, source)
      uri = URI.parse("#{target.base_url}#{source['path']}")
      uri if uri.is_a?(URI::HTTP) && uri.host.present?
    rescue URI::InvalidURIError
      nil
    end

    def host_key(uri) = uri.port == uri.default_port ? uri.host.downcase : "#{uri.host.downcase}:#{uri.port}"

    # The source's own headers plus the credential's, or nil when the source
    # names a credential that cannot be resolved.
    def request_headers(target, source)
      headers = source["headers"].to_h.transform_keys { |name| name.to_s.downcase }.transform_values(&:to_s)
      return headers if source["credential"].blank?

      credential_id = target.credential_id_for(source["credential"])
      resolved = credential_id && CredentialLookup.resolve(credential_id, target: target)
      resolved && headers.merge(resolved.headers)
    end

    def fetch(uri, method, headers, json_path)
      request = (method == "POST" ? Net::HTTP::Post : Net::HTTP::Get).new(uri)
      headers.each { |name, value| request[name] = value }
      response = @http.start(
        uri.host, uri.port, use_ssl: uri.scheme == "https",
        open_timeout: TIMEOUT_SECONDS, read_timeout: TIMEOUT_SECONDS
      ) { |connection| connection.request(request) }
      return unreadable(:status_not_ok) unless response.is_a?(Net::HTTPSuccess)

      body = response.body.to_s
      return unreadable(:body_too_large) if body.bytesize > MAX_BODY_BYTES

      extract(body, json_path)
    rescue Timeout::Error, SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError
      unreadable(:request_failed)
    end

    def extract(body, json_path)
      document = JSON.parse(body)
      found, value = query(document, json_path)
      return unreadable(:path_missing) unless found

      revision = revision_string(value)
      revision ? Result.ok(revision) : unreadable(:not_a_revision)
    rescue JSON::ParserError
      unreadable(:not_json)
    end

    # A revision is a non-empty string or an integer; anything else (an
    # object, a list, null, a boolean) is not one.
    def revision_string(value)
      text = case value
      when String then value.strip
      when Integer then value.to_s
      end
      text unless text.nil? || text.empty? || text.length > DeployEvent::REVISION_MAX_LENGTH
    end

    # The JSONPath subset the runner accepts: $ followed by .name, [n] and
    # ['name'] segments. Returns [found, value].
    def query(document, path)
      segments = parse(path)
      return [ false, nil ] unless segments

      segments.reduce([ true, document ]) do |(_found, current), segment|
        step = descend(current, segment)
        return [ false, nil ] unless step

        [ true, step.first ]
      end
    end

    def descend(current, segment)
      if segment.is_a?(Integer)
        [ current[segment] ] if current.is_a?(Array) && segment < current.length
      elsif current.is_a?(Hash) && current.key?(segment)
        [ current[segment] ]
      end
    end

    def parse(path)
      return nil unless path.to_s.start_with?("$")

      rest = path[1..]
      segments = []
      until rest.empty?
        match = SEGMENT.match(rest)
        return nil unless match

        segments << (match[1] || match[3] || match[2].to_i)
        rest = match.post_match
      end
      segments
    end
  end
end
