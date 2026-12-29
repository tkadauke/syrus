module DataInvariants
  class ConnectionSelection
    def initialize(context)
      @context = context
      @policy = ActionPolicy.new(context)
      @service = Syrus::Host::DatabaseProfiles.connections(context:, consumer: "data_invariants")
    end

    def choices(target = nil)
      deny! unless target || @context.user.admin?
      @policy.authorize_target!(target, :connections) if target
      Array(@service&.invariant_choices).filter_map do |profile|
        next if target && target.adapter != profile[:engine]

        { id: profile[:id], label: safe(profile[:label]), engine: profile[:engine],
          database: safe(profile[:default_database]), schema: ("public" if profile[:engine] == "postgresql") }.compact
      end
    end

    def options(target)
      connections = choices(target)
      result = { connections:, replica: target.replica_credential_id.present?, reset_required: target.rules.exists? }
      [ :connection_id, :replica_connection_id ].each do |key|
        id = target[key]
        next unless id && connections.any? { |item| item[:id] == id }

        profile = ProfileBinding.resolve(@context, id)
        credential = key == :connection_id ? target.credential_id : target.replica_credential_id
        result[key] = id if profile && profile.credential_store_credential_id == credential
      end
      result
    end

    def bind!(target, connection_id:, replica_connection_id: nil, confirm_reset: false, name: nil)
      Target.transaction do
        @policy.authorize_target!(target, :connections)
        deny! unless Target::EXTERNAL_ADAPTERS.include?(target.adapter)
        # Match publication's lock order and reject rules added during acquisition.
        rules = target.persisted? ? target.rules.lock.order(:id).to_a : []
        if target.persisted?
          target.lock!
          deny! unless target.rules.lock.order(:id).pluck(:id) == rules.map(&:id)
        end
        deny! unless target.replica_credential_id.present? == replica_connection_id.present?
        primary = resolve(target, connection_id)
        replica = resolve(target, replica_connection_id) if replica_connection_id
        if rules.any?
          deny! unless confirm_reset == true
          @policy.authorize_target!(target, :edit, :activate, :cursor, :test)
          suspend!(rules)
        end
        target.name = name if name
        target.update!(connection_id: primary.id, credential_id: primary.credential_store_credential_id,
          replica_connection_id: replica&.id, replica_credential_id: replica&.credential_store_credential_id)
      end
    end

    private

    def suspend!(rules)
      published = RuleVersion.where(rule_id: rules.map(&:id)).distinct.pluck(:rule_id).to_set
      rules.each do |rule|
        rule.assign_attributes(enabled: false, active_version_id: nil, pending_cursor: nil, pending_filing_check_id: nil,
          invalid_reason: (published.include?(rule.id) ? { code: "connection_changed" } : nil))
        rule.save!(context: :activation)
      end
    end

    def deny! = raise(ActiveRecord::RecordNotFound)

    def resolve(target, id)
      profile = @service&.invariant_access(id)&.resolve(lock: true)&.profile
      deny! unless profile && profile.engine == target.adapter
      profile
    rescue Syrus::Host::DatabaseProfiles::Unavailable
      deny!
    end

    def safe(value)
      value.to_s.truncate(100) unless value.to_s.match?(%r{://|@|[[:cntrl:]]|(?:password|token|secret|pwd)\s*[:=]}i)
    end
  end
end
