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

      scope.find_in_batches(batch_size: 100).flat_map do |targets|
        preview = load_profiles(targets, lock: false) unless apply || rollback
        targets.map { |target| process(target, mappings, apply, rollback, preview) }
      end
    end

    private

    Batch = Data.define(:credentials, :candidates, :authorized, :sources)

    def process(target, mappings, apply, rollback, preview)
      @target = target
      if apply
        target.with_lock(requires_new: true) { migrate(mappings, apply, rollback, nil) }
      else
        migrate(mappings, apply, rollback, preview)
      end
    rescue Unresolved => error
      report(error.message, [])
    rescue CredentialStore::Broker::Error, Database::Unavailable, Profiles::Unavailable, ActiveRecord::RecordInvalid
      report("unavailable", [])
    end

    def migrate(mappings, apply, rollback, preview)
      raise Unresolved, "binding_changed" unless Target::EXTERNAL_ADAPTERS.include?(@target.adapter)

      ids = mappings[@target.id]
      if mappings.key?(@target.id)
        raise ArgumentError unless Array === ids && ids.size == references.size &&
          ids.all? { |id| (Integer === id && id.positive?) || (!rollback && id == "create") }
      end
      rollback ? unbind(ids, apply) : bind(ids, apply, preview)
    end

    def references(target = @target) = [ target.credential_id, target.replica_credential_id ].compact
    def bindings = [ @target.connection_id, @target.replica_connection_id ].compact

    def unbind(ids, apply)
      return report("unbound", []) if bindings.empty?
      raise Unresolved, "binding_changed" unless bindings == ids && @target.connection_id

      @target.update_columns(connection_id: nil, replica_connection_id: nil) if apply
      report(apply ? "unbound" : "would_unbind", ids)
    end

    # Only previews share a snapshot. Apply reloads under the target lock and
    # locks credentials in order before looking for competing profiles.
    def load_profiles(targets, lock:)
      refs = targets.flat_map { |target| references(target) }.uniq
      credentials = CredentialStore::Credential.active.where(id: refs).order(:id).lock(lock).index_by(&:id)
      profiles = targets.group_by(&:adapter).flat_map do |engine, group|
        Profiles.list(context: @context, engine:, credential_ids: group.flat_map { |target| references(target) }.uniq)
      end
      candidates = profiles.group_by { |profile| [ profile.engine, profile.credential_store_credential_id ] }
      service = Profiles.connections(context: @context, consumer: "data_invariants")
      authorized = Array(service&.invariant_profiles(profiles.map(&:id), lock:)).index_by(&:id)
      Batch.new(credentials, candidates, authorized, sources_for(targets))
    end

    def bind(ids, apply, preview)
      if bindings.any?
        raise Unresolved, "incomplete" unless bindings.size == references.size && @target.connection_id
        raise Unresolved, "binding_changed" if ids && ids != bindings
        ids = bindings
      end

      batch = preview || load_profiles([ @target ], lock: true)
      profiles = references.map.with_index do |ref, i|
        plan(batch, ref, ids&.fetch(i))
      end
      changed = changed_source?(profiles.last, batch.sources.fetch(@target.id, []))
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

    def plan(batch, ref, explicit)
      credential = batch.credentials[ref]
      candidates = batch.candidates.fetch([ @target.adapter, ref ], [])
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
        raise Unresolved, "unavailable" unless batch.authorized[profile.id] == profile
      end
      Database.adapter_for(@target).migration_profile(@context, credential, profile)
    end

    def sources_for(targets)
      versions = RuleVersion.joins(:rule).where(data_invariants_rules: { target_id: targets.map(&:id) })
      latest = versions.where(<<~SQL)
        data_invariants_rule_versions.number = (SELECT MAX(v.number) FROM data_invariants_rule_versions v
                  WHERE v.rule_id = data_invariants_rule_versions.rule_id)
      SQL
      active = versions.where("data_invariants_rule_versions.id = data_invariants_rules.active_version_id")
      latest.or(active).pluck("data_invariants_rules.target_id", :evaluation).group_by(&:first)
    end

    def changed_source?(profile, sources)
      fingerprint = ProfileBinding::Endpoint.new(profile.host, profile.port, profile.default_database, profile.username).fingerprint
      expected = [ @target.id, @target.read_credential_id, @target.adapter, fingerprint ]
      sources.any? do |_, evaluation|
        evaluation.values_at("target_id", "credential_id", "adapter", "source_fingerprint") != expected
      end
    end
  end
end
