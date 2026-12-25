require "base64"
require "json"
require "uri"

module Monitors
  # Checks that a credential-store credential a target names exists and is
  # usable. Only the name and its status are read; the payload is never loaded.
  class CredentialLookup
    # => :ok, :missing or :ambiguous
    def self.call(name)
      matches = ::CredentialStore::Credential.active.where(name: name.to_s).limit(2).to_a.reject(&:expired?)
      return :missing if matches.empty?

      matches.one? ? :ok : :ambiguous
    end

    # The request headers a credential attaches and every secret value in it.
    # The payload is either JSON ({"token"}, {"username", "password"} or
    # {"header", "value"}) or a bare string, which is a bearer token. Returns
    # nil when the credential is missing or ambiguous or its payload has no
    # usable shape.
    Resolved = Data.define(:headers, :secrets)

    # The identity a monitor acts as when it leases a credential: the user who
    # authored the version (or requested the dry run). The broker applies that
    # user's scope visibility to it and nothing else.
    Context = Struct.new(:user, keyword_init: true) do
      def repository = nil
      def job = nil
      def workflow = nil
      def run = nil
      def chat_session = nil
      def surface = "api"
      def run? = false
      def allowed_repository_ids = []
    end

    PURPOSE = "monitor run".freeze
    # One lease covers one request, including its response. The request's own
    # timeout is capped so it always ends inside the lease.
    LEASE_TTL = 120.seconds
    TOOL_NAME = "monitors".freeze

    # The broker refused the lease, or the credential has no usable shape.
    class Unavailable < StandardError; end

    # Leases the credential through the Credential Store broker for one
    # destination and yields what it attaches to a request while the lease is
    # active. The broker enforces scope, expiry, allowed tools and the
    # credential's destination constraints for that host and audits the lease,
    # which is released when the block returns. The credential material never
    # leaves the block: the caller performs the request inside it and returns
    # only what the request produced (which the broker scrubs).
    def self.with_request(name, user:, host:, url:)
      raise Unavailable unless user

      context = Context.new(user: user)
      credential = ::CredentialStore::Broker.resolve_credential!(context: context, credential_ref: name.to_s)
      ::CredentialStore::Broker.with_credential_payload(
        context: context, credential: credential.id, type: credential.credential_type,
        purpose: PURPOSE, tool_name: TOOL_NAME, target: { host: host, url: url }, expires_in: LEASE_TTL
      ) do |payload, _lease|
        resolved = headers_for(payload.to_s)
        raise Unavailable unless resolved

        yield resolved
      end
    rescue ::CredentialStore::Broker::Error
      raise Unavailable
    end

    def self.headers_for(payload)
      data = parse(payload)
      return bearer(data) if data.is_a?(String)
      return nil unless data.is_a?(Hash)

      if data["token"].is_a?(String) && !data["token"].empty?
        bearer(data["token"])
      elsif data["username"].is_a?(String) && data["password"].is_a?(String)
        encoded = Base64.strict_encode64("#{data['username']}:#{data['password']}")
        Resolved.new(headers: { "authorization" => "Basic #{encoded}" }, secrets: [ data["password"], encoded ])
      elsif data["header"].is_a?(String) && data["value"].is_a?(String) && !data["value"].empty?
        Resolved.new(headers: { data["header"].downcase => data["value"] }, secrets: [ data["value"] ])
      end
    end

    def self.bearer(token) = Resolved.new(headers: { "authorization" => "Bearer #{token}" }, secrets: [ token ])

    def self.parse(payload)
      parsed = JSON.parse(payload)
      parsed.is_a?(Hash) ? parsed : payload
    rescue JSON::ParserError
      payload
    end

    private_class_method :headers_for, :bearer, :parse
  end
end
