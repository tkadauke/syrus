module DataInvariants
  # Run from the operator console. The schema migration deliberately leaves
  # ambiguous rows unbound. Each primary/replica pair commits together.
  class ProfileMigration
    Profiles = Syrus::Host::DatabaseProfiles
    class Unresolved < StandardError; end

    def initialize(user:)
      raise Unresolved unless user.persisted? && user.admin? && CredentialStore.enabled?

      @context = Syrus::Host::ToolContext.new(surface: :admin, role: nil, user:)
    end

    def call(apply: false, mappings: {}, rollback: false)
      raise ArgumentError unless [ true, false ].include?(apply) && [ true, false ].include?(rollback)
      scope = Target.where(adapter: Target::EXTERNAL_ADAPTERS)
      scope = scope.where(id: mappings.keys) if mappings.any? || rollback
      raise ArgumentError unless mappings.keys.all? { |id| Integer === id } && (mappings.empty? || scope.count == mappings.size)

      scope.find_each.map do |target|
        @target = target
        target.with_lock(requires_new: true) do
          raise Unresolved, "binding_changed" unless Target::EXTERNAL_ADAPTERS.include?(target.adapter)

          ids = mappings[target.id]
          if mappings.key?(target.id)
            raise ArgumentError unless Array === ids && ids.size == references.size &&
              ids.all? { |id| Integer === id && id.positive? }
          end
          rollback ? unbind(ids, apply) : bind(ids, apply)
        end
      rescue Unresolved => error
        report(error.message, [])
      rescue CredentialStore::Broker::Error, Database::Unavailable, Profiles::Unavailable, ActiveRecord::RecordInvalid
        report("unavailable", [])
      end
    end

    private

    def references = [ @target.credential_id, @target.replica_credential_id ].compact
    def bindings = [ @target.connection_id, @target.replica_connection_id ].compact

    def unbind(ids, apply)
      return report("unbound", []) if bindings.empty?
      raise Unresolved, "binding_changed" unless bindings == ids && @target.connection_id

      @target.update_columns(connection_id: nil, replica_connection_id: nil) if apply
      report(apply ? "unbound" : "would_unbind", ids)
    end

    def bind(ids, apply)
      if bindings.any?
        raise Unresolved, "incomplete" unless bindings.size == references.size && @target.connection_id
        raise Unresolved, "binding_changed" if ids && ids != bindings
        ids = bindings
      end

      # Serialize creation across targets that share a credential. Plan both
      # sides before writing either profile, even for explicit mappings.
      CredentialStore::Credential.where(id: references).order(:id).lock.load
      profiles = references.map.with_index { |ref, i| plan(ref, ids&.fetch(i)) }
      changed = changed_source?(profiles.last)
      return report("reset_required", profiles.map(&:id), true) if changed && !ids
      return report("bound", bindings, changed) if bindings.any?

      created = {}
      selected = profiles.map do |profile|
        next profile.id if profile.id
        next "create" unless apply

        ref = profile.credential_store_credential_id
        created[ref] ||= Profiles.save_postgresql!(context: @context, attributes: profile.to_h) { ref }.id
      end
      @target.update_columns(connection_id: selected.first, replica_connection_id: selected[1]) if apply
      report(apply ? "bound" : "would_bind", selected, changed)
    end

    def report(status, ids, reset = false)
      { target_id: @target.id, status:, connection_ids: ids, reset_required: reset }
    end

    def plan(ref, explicit)
      credential = CredentialStore::Credential.active.find_by(id: ref)
      raise Unresolved, "unavailable" unless credential && !credential.expired?

      candidates = Profiles.list(context: @context).select do |profile|
        profile.engine == @target.adapter && profile.credential_store_credential_id == ref
      end
      candidates.select! { |profile| profile.id == explicit } if explicit
      raise Unresolved, "missing" if explicit && candidates.empty?
      raise Unresolved, "ambiguous" if candidates.many?

      profile = candidates.first
      if profile
        raise Unresolved, "unavailable" unless ProfileBinding.resolve(@context, profile.id, lock: true) == profile
      end
      Database.adapter_for(@target).migration_profile(@context, credential, profile)
    end

    def changed_source?(profile)
      fingerprint = ProfileBinding::Endpoint.new(profile.host, profile.port, profile.default_database, profile.username).fingerprint
      @target.rules.any? do |rule|
        [ rule.current_version, rule.active_version ].compact.uniq.any? do |version|
          version.evaluation.values_at("target_id", "credential_id", "adapter", "source_fingerprint") !=
            [ @target.id, @target.read_credential_id, @target.adapter, fingerprint ]
        end
      end
    end
  end
end
