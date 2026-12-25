module Monitors
  # A target as the Targets page and the editor read it. Credentials appear by
  # reference name only; the credential store's payload is never read here.
  class TargetView
    def self.call(target)
      {
        id: target.id,
        name: target.name,
        base_url: target.base_url,
        allowed_hosts: target.allowed_hosts,
        credential_refs: target.credential_refs,
        revision_source: target.revision_source,
        observed_revision: target.observed_revision,
        repository_id: target.repository_id,
        repository: target.repository&.slug,
        monitors_count: target.monitors.size
      }
    end

    def self.all
      Target.includes(:monitors).order(:name).map { |target| call(target) }
    end

    # The repositories a target can be linked to for filing fix Jobs.
    def self.repositories
      Syrus::Host::Repositories.active.order(:owner, :name).map { |repository| { id: repository.id, slug: repository.slug } }
    end

    # The credential names a target may reference: names and types only.
    def self.credentials
      ::CredentialStore::Credential.active.order(:name).reject(&:expired?).map do |credential|
        { name: credential.name, credential_type: credential.credential_type }
      end
    end
  end
end
