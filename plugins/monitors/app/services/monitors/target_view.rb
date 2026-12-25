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
        repository_id: target.repository_id,
        repository: repository_of(target),
        observed_revision: target.observed_revision,
        monitors_count: target.monitors.size
      }
    end

    def self.repository_of(target)
      repository = target.repository
      repository && { id: repository.id, slug: repository.slug }
    end

    def self.all
      Target.includes(:monitors, :repository).order(:name).map { |target| call(target) }
    end

    # The repositories a target can link, for the Targets page: the ones the
    # signed-in user can write to, since a fix Job is filed on the link.
    def self.repositories
      Syrus::Host::Repositories.writable_by(Syrus::Host::Current.user).active.order(:owner, :name).map { |repository| { id: repository.id, slug: repository.slug } }
    end

    # The credential names a target may reference: names and types only.
    def self.credentials(user: nil)
      relation = user ? ::CredentialStore::ManagementAuthorization.new(user).visible_scope : ::CredentialStore::Credential.all
      relation.active.order(:name).reject(&:expired?).map do |credential|
        { name: credential.name, credential_type: credential.credential_type }
      end
    end
  end
end
