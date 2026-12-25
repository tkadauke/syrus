require "base64"
require "json"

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

    # The credentials a target may reference, as non-secret choices: the name
    # and type only. The payload is never selected.
    def self.choices
      ::CredentialStore::Credential.active.select(:id, :name, :credential_type, :expires_at).order(:name).reject(&:expired?)
        .map { |credential| { name: credential.name, credential_type: credential.credential_type } }
    end

    # The request headers a credential attaches and every secret value in it.
    # The payload is either JSON ({"token"}, {"username", "password"} or
    # {"header", "value"}) or a bare string, which is a bearer token. Returns
    # nil when the credential is missing or ambiguous or its payload has no
    # usable shape.
    Resolved = Data.define(:headers, :secrets)

    def self.resolve(name)
      matches = ::CredentialStore::Credential.active.where(name: name.to_s).limit(2).to_a.reject(&:expired?)
      return nil unless matches.one?

      headers_for(matches.first.payload.to_s)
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
