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
              ids.all? { |id| (Integer === id && id.positive?) || (!rollback && id == "create") }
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
      credentials = CredentialStore::Credential.active.where(id: references).order(:id).lock.index_by(&:id)
      candidates = Profiles.list(context: @context, engine: @target.adapter, credential_ids: references)
        .group_by(&:credential_store_credential_id)
      profiles = references.map.with_index do |ref, i|
        plan(credentials[ref], candidates.fetch(ref, []), ids&.fetch(i))
      end
      changed = changed_source?(profiles.last)
      return report("reset_required", profiles.map { |profile| profile.id || "create" }, true) if changed && !ids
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

    def plan(credential, candidates, explicit)
      raise Unresolved, "unavailable" unless credential && !credential.expired?

      if explicit == "create"
        raise Unresolved, "binding_changed" if candidates.any?
      elsif explicit
        candidates = candidates.select { |profile| profile.id == explicit }
        raise Unresolved, "missing" if candidates.empty?
      end
      raise Unresolved, "ambiguous" if candidates.many?

      profile = candidates.first
      if profile
        raise Unresolved, "unavailable" unless ProfileBinding.resolve(@context, profile.id, lock: true) == profile
      end
      Database.adapter_for(@target).migration_profile(@context, credential, profile)
    end

    def changed_source?(profile)
      fingerprint = ProfileBinding::Endpoint.new(profile.host, profile.port, profile.default_database, profile.username).fingerprint
      expected = [ @target.id, @target.read_credential_id, @target.adapter, fingerprint ]
      versions = RuleVersion.where(rule_id: @target.rules.select(:id))
      latest = versions.where(<<~SQL)
        number = (SELECT MAX(v.number) FROM data_invariants_rule_versions v
                  WHERE v.rule_id = data_invariants_rule_versions.rule_id)
      SQL
      active = versions.where(id: @target.rules.select(:active_version_id))
      latest.or(active).pluck(:evaluation).any? do |evaluation|
        evaluation.values_at("target_id", "credential_id", "adapter", "source_fingerprint") != expected
      end
    end
  end
end
