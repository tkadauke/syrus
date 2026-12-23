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
  end
end
