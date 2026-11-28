module MaintenanceTasks
  module Definitions
    class JobClosureReasonBackfill < Base
      key "job_closure_reason_backfill"
      title "Normalize Job closure reasons"
      summary "Normalizes legacy or missing closure reasons and records backfill provenance."
      category "repair"
      recurrence "one_off"
      required_role "admin"
      concurrency_key "job_closure_reason_backfill"
      batch_size 100
      max_parallelism 1

      step "normalize", "Normalize closure reasons", "Walks closed Jobs in primary-key windows and updates only rows with a deterministic mapping."

      def estimate_total_units = scope.count
      def pending_reason = "#{estimate_total_units} closed Job(s) have legacy closure metadata."

      def perform_batch(task)
        task.current_step_key = "normalize"
        task.current_step_title = "Normalize closure reasons"
        after_id = task.checkpoint.to_h["after_id"].to_i
        jobs = scope.where("jobs.id > ?", after_id).order(:id).limit(batch_size).to_a
        changed = jobs.count { |job| normalize!(job) }
        task.checkpoint = task.checkpoint.to_h.merge("after_id" => jobs.last&.id || after_id)
        done = jobs.length < batch_size

        Result.new(done:, processed: jobs.length, failed: 0,
                   message: "Checked #{jobs.length} Job(s); normalized #{changed}.", level: "info")
      end

      private

      def scope
        Job.closed_threads.where(closure_reason: [ nil, "pr_approved", "no_changes", "cancelled" ])
      end

      def normalize!(job)
        reason, references = mapping_for(job)
        return false unless reason

        metadata = {
          "actor_type" => "system", "via" => "backfill",
          "closure_reason" => reason, "closure_references" => references
        }.compact
        Job.transaction do
          job.update_columns(closure_reason: reason, updated_at: Time.current)
          transition = StateTransition.for_subject(job).where(to_state: "closed").recent.first
          transition&.update!(metadata: transition.metadata.to_h.merge(metadata))
        end
        true
      end

      def mapping_for(job)
        case job.closure_reason
        when "pr_approved"
          [ job.landed_sha.present? ? "pr_merged" : "pr_closed", [] ]
        when "no_changes"
          [ "not_needed", [] ]
        when nil
          [ "main_grader", [] ] if job.main_grader?
        when "cancelled"
          [ "duplicate", [ { "type" => "job", "id" => job.canonical_job_id } ] ] if job.canonical_job_id
        end
      end
    end
  end
end
