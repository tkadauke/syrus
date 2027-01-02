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
        rule_ids = target.persisted? ? target.rules.lock.order(:id).pluck(:id) : []
        if target.persisted?
          target.lock!
          yield if block_given?
          deny! unless target.rules.lock.order(:id).pluck(:id) == rule_ids
        end
        deny! unless target.replica_credential_id.present? == replica_connection_id.present?
        deny! if connection_id == replica_connection_id
        primary = resolve(target, connection_id)
        replica = resolve(target, replica_connection_id) if replica_connection_id
        if rule_ids.any?
          deny! unless confirm_reset == true
          @policy.authorize_target!(target, :edit, :activate, :cursor, :test)
          suspend!(rule_ids)
        end
        target.name = name if name
        target.update!(connection_id: primary.id, credential_id: primary.credential_store_credential_id,
          replica_connection_id: replica&.id, replica_credential_id: replica&.credential_store_credential_id)
      end
    end

    private

    def suspend!(rule_ids)
      published = RuleVersion.where(rule_id: rule_ids).distinct.pluck(:rule_id)
      reset = { enabled: false, active_version_id: nil, pending_cursor: nil, pending_filing_check_id: nil, updated_at: Time.current }
      Rule.where(id: published).update_all(reset.merge(invalid_reason: { code: "connection_changed" }))
      Rule.where(id: rule_ids - published).update_all(reset.merge(invalid_reason: nil))
      # Bulk updates bypass Rule#stop_checks. Preserve the queued/running transition order for the whole target.
      Check.where(rule_id: rule_ids).disable_active!(code: "rule_invalid")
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
      return unless String === value && value.match?(/\A[\p{L}\p{N} ._()-]{1,100}\z/)
      return if value.match?(/(?:authorization|bearer|api[ _-]?key|password|token|secret|pwd|credential)/i)
      return unless Syrus::Host::CommandRedactor.redact(value) == value
      return unless Syrus::Host::ToolPayloadRedactor.redact_text(value) == value

      value
    end
  end
end
