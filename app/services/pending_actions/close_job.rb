module PendingActions
  class CloseJob < Base
    action_key "close_job"
    repairs_job!

    def execute
      job = payload["operation"] ? execution_repair_job! : repair_action_job
      definition = Job::ClosureReason.fetch(Job::ClosureReason.normalize(payload.fetch("closure_reason")))
      references = Array(payload["references"])
      note = payload["note"].to_s.strip.presence
      validate_requirements!(definition, references, note)
      canonical_job = canonical_job_for(definition, references, job)

      progress!("Closing #{job.slug} as #{definition.reason}...")
      actor = action.subject
      actor_type = closure_actor_type(actor)
      actor_id = actor&.id || (action.requested_by == "agent" ? action.chat_session_id : user.id)
      metadata = { "actor_type" => actor_type, "actor_id" => actor_id, "chat_session_id" => action.chat_session_id, "via" => "tool" }.compact
      if payload["operation"]
        return Repairs::JobOperation.call(job:, user:, operation: payload.fetch("operation"), origin: "tool", note:, metadata:, references:)
      end

      StateTransition.with_source("operator", user:, reason: definition.reason, metadata:) do
        Repairs::JobOperation.with_execution_lock(job, user) do
          job.cancel_active_execution!
          job.update!(canonical_job:) if canonical_job
          job.close_with_reason!(definition.reason, references:, note:)
        end
      end
      job.reload
    end

    def validate_payload(errors)
      errors.add(:payload, "job_id is required") unless payload["job_id"].present?
      # A request stored before a rename keeps the legacy name (F175, as F170).
      definition = payload["closure_reason"].present? && Job::ClosureReason.find(Job::ClosureReason.normalize(payload["closure_reason"]))
      errors.add(:payload, "closure_reason is invalid") unless definition
      if payload["operation"] && Repairs::JobOperation::CLOSURES[payload["operation"]] != definition&.reason
        errors.add(:payload, "operation and reason disagree")
      end
      validate_requirements!(definition, Array(payload["references"]), payload["note"], errors:) if definition
    end

    def execution_label = "Closing job..."
    def action_detail = "job_id: #{payload['job_id']}, closure_reason: #{payload['closure_reason']}"
    def presentation_label = "Close #{presentation_job_slug} as #{payload['closure_reason']}"
    def presentation_detail = payload["note"].presence

    private

    def repair_action_job_or_nil
      payload["operation"] ? execution_repair_job! : super
    end

    def repair_availability_entry
      operation = payload["operation"]
      return unless Repairs::JobOperation::CLOSURES.key?(operation)

      job = repair_action_job_or_nil
      Repairs::Availability.new(job).public_send(operation) if job
    end

    def canonical_job_for(definition, references, job)
      return unless definition.reason == "duplicate"

      reference = references.find { |candidate| candidate.to_h.stringify_keys["type"] == "job" }
      raise ArgumentError, "duplicate requires a canonical Job reference" unless reference

      id = reference.to_h.stringify_keys.fetch("id")
      canonical = user.admin? ? Job.find(id) : Job.visible_to(user).find(id)
      if canonical == job || canonical.repository_id != job.repository_id
        raise ArgumentError, "duplicate canonical Job must be another accessible Job in the same repository"
      end
      canonical
    end

    def closure_actor_type(actor)
      Job::ClosureActor.type_for(actor, requested_by: action.requested_by)
    end

    def validate_requirements!(definition, references, note, errors: nil)
      messages = []
      messages << "#{definition.reason} requires a reference" if definition.requires_reference && references.empty?
      messages << "#{definition.reason} requires a note" if definition.requires_note && note.to_s.strip.blank?
      return messages.each { |message| errors.add(:payload, message) } if errors
      raise ArgumentError, messages.join(", ") if messages.any?
    end
  end
end
