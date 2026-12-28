module PendingActions
  class ApiInvocation
    include ActiveModel::Model

    attr_reader :action_key, :payload, :reason, :repository, :user, :result, :before_snapshot, :after_snapshot

    def initialize(action_key:, payload:, reason:, user:, repository: nil)
      @action_key = action_key.to_s
      @payload = payload.to_h.deep_stringify_keys
      @reason = reason.to_s.strip
      @user = user
      @repository = repository
      @before_snapshot = {}
      @after_snapshot = {}
      @progress = []
      @result = nil
      super({})
    end

    def call
      validate!

      command.authorize_execution!
      capture_before_snapshot!(command)
      update_confirmation_progress!("running", command.execution_label)
      @result = command.execute
      capture_after_snapshot!(command)
      audit_success!(command)
      result
    end

    def validate!
      raise UnknownAction, "unknown pending action: #{action_key}" unless command_class

      errors.add(:reason, "is required") if reason.blank?
      errors.add(:base, unsupported_action_message) if unsupported_action_message
      raise ActiveRecord::RecordInvalid, self if errors.any?

      command.validate_payload(errors)
      raise ActiveRecord::RecordInvalid, self if errors.any?
    end

    def id = nil
    def chat_session = nil
    def chat_session_id = nil
    def pending_action_group_id = nil
    def repository_id = repository&.id
    def action = action_key
    def requested_by = "operator"
    def new_record? = true

    def update!(attrs)
      @payload = attrs[:payload].to_h.deep_stringify_keys if attrs.key?(:payload)
      true
    end

    def update_column(name, value)
      update!(name => value)
    end

    def update_confirmation_progress!(status, step)
      @progress << { status: status, step: step, at: Time.current }
      true
    end

    def progress
      @progress.dup
    end

    private

    def command
      @command ||= command_class.new(self)
    end

    def command_class
      @command_class ||= PendingActions.for(action_key)
    rescue UnknownAction
      nil
    end

    def unsupported_action_message
      reason = command_class&.api_invocation_blocked_reason
      return nil unless reason

      "#{action_key} #{reason} and cannot be invoked through the admin API"
    end

    def capture_before_snapshot!(command)
      return unless command.repair_action?

      update_confirmation_progress!("running", "Capturing before snapshot...")
      @before_snapshot = RepairAuditSnapshot.capture(command.repair_snapshot_targets)
    end

    def capture_after_snapshot!(command)
      return unless command.repair_action?

      update_confirmation_progress!("running", "Capturing after snapshot...")
      @after_snapshot = RepairAuditSnapshot.capture(command.repair_snapshot_targets)
    end

    def audit_success!(command)
      AdminAction.log!(
        user: user,
        action: "pending_action_#{action_key}",
        params: RepairAuditPayload.build(pending_action: self, record: result, outcome: audit_outcome)
      )
    end

    def audit_outcome
      return "applied" unless before_snapshot == after_snapshot

      "noop"
    end

    def result_payload
      return nil unless result

      {
        type: result.class.name,
        id: result.respond_to?(:id) ? result.id : nil,
        slug: result.respond_to?(:slug) ? result.slug : nil
      }.compact
    end
  end
end
