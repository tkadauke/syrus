module PendingActions
  class Base
    DEFERRED_CONFIRMATION = Object.new.freeze

    def self.preload_tool_card_outcomes(_actions) = {}
    def self.include_terminal_tool_card_outcome? = false

    def self.admin_only!
      @admin_only = true
    end

    def self.admin_only?
      admin_only_declared? || action_key.start_with?("admin_")
    end

    # Inherited: an action under an admin-only abstract base is admin-only too.
    # Only the declaration walks the ancestry; action_key raises on an abstract
    # class (F174).
    def self.admin_only_declared?
      @admin_only == true || (superclass.respond_to?(:admin_only_declared?) && superclass.admin_only_declared?)
    end

    def self.requires_chat_session!
      @requires_chat_session = true
    end

    def self.requires_chat_session?
      @requires_chat_session == true
    end

    def self.requires_persisted_invocation!(reason = "requires a persisted pending action record")
      @requires_persisted_invocation_reason = reason
    end

    def self.requires_persisted_invocation?
      @requires_persisted_invocation_reason.present?
    end

    def self.api_invokable?
      !requires_chat_session? && !requires_persisted_invocation?
    end

    def self.api_invocation_blocked_reason
      return "requires a chat session" if requires_chat_session?
      return @requires_persisted_invocation_reason if requires_persisted_invocation?

      nil
    end

    def self.action_key(key = nil)
      if key
        @action_key = key.to_s
        PendingActions.register(self)
      elsif instance_variable_defined?(:@action_key)
        @action_key
      else
        raise NotImplementedError, "#{name} must define an action_key"
      end
    end

    # Marks the action as an operator repair against a single Job, with the
    # default before/after snapshot target of that Job. Actions repairing a
    # different kind of record (e.g. an Epic) should override
    # `repair_action?`/`repair_snapshot_targets` directly instead.
    def self.repairs_job!
      define_method(:repair_action?) { true }
      define_method(:repair_snapshot_targets) { [ repair_action_job_or_nil ] }
    end

    def self.availability_operation(operation = nil)
      return @availability_operation = operation.to_s if operation

      @availability_operation || (superclass.availability_operation if superclass.respond_to?(:availability_operation))
    end

    def initialize(action)
      PendingActions::Invocation.assert_compatible!(action)
      @action = action
    end

    def execute
      require_admin!
      perform
    end

    def authorize_execution!
      Actions::RecoveryRequest.revalidate!(action) if payload.key?("recovery_guard")
      require_admin! if self.class.admin_only?
    end

    def validate_availability(errors)
      entry = repair_availability_entry
      return unless entry && !entry.available?

      errors.add(:payload, entry.message)
    end

    def revalidate_availability!
      entry = repair_availability_entry
      return unless entry && !entry.available?

      raise PreconditionMoot.new(entry.message, reason_code: entry.reason_code)
    end

    def perform
      raise NotImplementedError
    end

    def validate_payload(errors)
      # no-op by default
    end

    def action_detail
      "id: #{@action.id}"
    end

    def execution_label
      "Running #{self.class.action_key.to_s.humanize(capitalize: false)}..."
    end

    def deferred_confirmation
      DEFERRED_CONFIRMATION
    end

    def group_confirmation_strategy = "independent"

    def confirmation_outcome = nil

    def repair_action?
      false
    end

    def repair_snapshot_targets
      []
    end

    # Chat-card presentation for this pending action, called by
    # App::Presentation.pending_action_label/.pending_action_detail. Pure
    # formatting from payload/action_key/existing helpers only -- no
    # resource-link lookups or authorization-sensitive DB fetches here, so
    # rendering a pending-action card never has execution side effects or
    # permission requirements. Conservative default matches the pre-registry
    # fallback behavior; override in a subclass (or a shared module/superclass
    # for a repeated shape) to give the action its own label/detail.
    def presentation_label
      payload["label"].presence || self.class.action_key.to_s.humanize
    end

    def presentation_detail
      nil
    end

    def presentation_resource
      nil
    end

    def tool_card_review
      nil
    end

    private

    attr_reader :action

    def repair_availability_entry
      operation = self.class.availability_operation
      return unless operation.present?

      job = repair_action_job_or_nil
      Repairs::Availability.new(job).public_send(operation) if job
    end

    def require_admin!
      raise ArgumentError, "Admin access required." unless user.admin?
    end

    def audit!(message, run:)
      return unless run

      JobLog.append!(
        run: run,
        chunk: "[operator repair] #{message}; reason=#{reason}",
        kind: "system"
      )
    end

    def payload
      @action.payload.to_h
    end

    def reason
      @action.reason.to_s.strip
    end

    def user
      @action.user
    end

    def chat_session
      session = @action.chat_session
      return session if session
      raise ArgumentError, "#{self.class.action_key} requires a ChatSession" if self.class.requires_chat_session?

      nil
    end

    def repository
      @action.repository
    end

    def action_job
      user.jobs.find(payload.fetch("job_id"))
    end

    # Resolve execution repairs before availability checks and audit snapshots.
    # The executor checks again on the locked Job.
    def execution_repair_job!
      visible = user.admin? ? Job.all : Job.visible_to(user)
      job = visible.find_by(id: payload.fetch("job_id")) ||
        raise(PreconditionMoot.new(I18n.t("repairs.availability.not_applicable"), reason_code: :not_applicable))
      return job if user.admin? || Job.visible_to(user).effectively_owned_by(user).exists?(id: job.id)

      raise PreconditionMoot.new(I18n.t("repairs.availability.execution_forbidden"), reason_code: "execution_forbidden")
    end

    def repair_action_job
      scope = user.admin? ? Job.all : user.jobs
      scope.find(payload.fetch("job_id"))
    end

    def repair_action_job_or_nil
      scope = user.admin? ? Job.all : user.jobs
      scope.find_by(id: payload["job_id"])
    end

    def action_user_job
      user.jobs.find(payload.fetch("job_id"))
    end

    def accessible_action_job
      accessible_action_job_or_nil || raise(ArgumentError, "Job is not accessible.")
    end

    def accessible_action_job_or_nil
      scope = user.admin? ? Job.visible_to(user, scope: Job.all) : Job.visible_to(user)
      scope.find_by(id: payload["job_id"])
    end

    def action_user_repository
      user.repositories.active.find(payload.fetch("repository_id"))
    end

    def action_user_document
      Document.where(
        attachable_type: "Repository",
        attachable_id: user.repositories.active.select(:id)
      ).find(payload.fetch("document_id"))
    end

    def document_filename(title)
      basename = title.to_s.parameterize.presence || "document"
      "#{basename.first(80)}.md"
    end

    def progress!(message)
      @action.update_confirmation_progress!("running", message)
    end

    def presentation_job_slug(id = payload["job_id"])
      App::Presentation.job_slug(id)
    end
  end
end
