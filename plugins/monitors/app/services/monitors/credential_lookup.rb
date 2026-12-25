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
    # One lease covers one request; the runner leases again for the next.
    LEASE_TTL = 60.seconds
    TOOL_NAME = "monitors".freeze

    # Leases the credential through the Credential Store broker, which enforces
    # scope, expiry, allowed tools and the credential's destination constraints
    # against every host the target lets a step reach, and audits each lease.
    # Returns nil when the user is unknown or the broker refuses.
    def self.resolve(name, user:, target:)
      return nil unless user

      context = Context.new(user: user)
      credential = ::CredentialStore::Broker.resolve_credential!(context: context, credential_ref: name.to_s)
      leased = nil
      destinations(target).each do |destination|
        # The broker scrubs what the block returns, so the payload is kept
        # outside it. It reaches the runner only through a one-request lease
        # (RunnerApi#lease_credential), never as part of the run's start.
        ::CredentialStore::Broker.with_credential_payload(
          context: context, credential: credential.id, type: credential.credential_type,
          purpose: PURPOSE, tool_name: TOOL_NAME, target: destination, expires_in: LEASE_TTL
        ) { |payload, _lease| (leased ||= payload.dup) && nil }
      end
      headers_for(leased.to_s)
    rescue ::CredentialStore::Broker::Error
      nil
    end

    # One broker target per host the target allows steps to reach.
    def self.destinations(target)
      base = URI.parse(target.base_url.to_s)
      urls = [ { host: base.host.to_s, url: target.base_url.to_s } ]
      Array(target.allowed_hosts).each do |entry|
        urls << { host: entry.to_s, url: "#{base.scheme}://#{entry}/" }
      end
      urls.uniq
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

    private_class_method :headers_for, :bearer, :parse, :destinations
  end
end
