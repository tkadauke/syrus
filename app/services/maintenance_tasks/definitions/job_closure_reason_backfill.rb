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

      MAPPERS = {
        "pr_approved" => :map_pr_approved,
        "no_changes" => :map_no_changes,
        nil => :map_missing,
        "cancelled" => :map_cancelled
      }.freeze

      # Provenance key on the closing StateTransition's metadata. "normalized"
      # means the reason was rewritten; "kept" means the row was examined and
      # its current reason (canonical "cancelled", or nil without evidence)
      # stays. Either way the row stops counting as pending, so the task
      # converges instead of re-counting rows it can never refine.
      PROVENANCE_KEY = "closure_reason_backfill"

      step "normalize", "Normalize closure reasons", "Walks closed Jobs in primary-key windows and updates only rows with a deterministic mapping."

      def pending? = !succeeded_once? && super
      def estimate_total_units = scope.count
      def pending_reason = "#{estimate_total_units} closed Job(s) have legacy closure metadata."

      def perform_batch(task)
        task.current_step_key = "normalize"
        task.current_step_title = "Normalize closure reasons"
        after_id = task.checkpoint.to_h["after_id"].to_i
        jobs = scope.where("jobs.id > ?", after_id).order(:id).limit(batch_size).to_a
        changed = jobs.count { |job| examine!(job) }
        task.checkpoint = task.checkpoint.to_h.merge("after_id" => jobs.last&.id || after_id)
        done = jobs.length < batch_size

        Result.new(done:, processed: jobs.length, failed: 0,
                   message: "Checked #{jobs.length} Job(s); normalized #{changed}.", level: "info")
      end

      private

      def scope
        Job.closed_threads.where(closure_reason: MAPPERS.keys).where.not(id: examined_job_ids)
      end

      def examined_job_ids
        StateTransition.where(subject_type: Job.polymorphic_name, to_state: "closed")
          .where("JSON_EXTRACT(metadata, '$.#{PROVENANCE_KEY}') IS NOT NULL")
          .select(:subject_id)
      end

      # Returns true when the closure reason changed. A row without a
      # deterministic mapping is still marked examined so it stops counting.
      def examine!(job)
        transition = closing_transition(job)
        reason, references = mapping_for(job, transition)
        provenance = closure_provenance(transition)
        if reason
          record!(job, transition, provenance.merge(
            "closure_reason" => reason, "closure_references" => references, PROVENANCE_KEY => "normalized"
          ).compact, reason:)
        else
          record!(job, transition, provenance.merge(PROVENANCE_KEY => "kept").compact)
        end
        reason.present?
      end

      def record!(job, transition, metadata, reason: nil)
        Job.transaction do
          job.update_columns(closure_reason: reason, updated_at: Time.current) if reason
          if transition
            transition.update!(metadata: transition.metadata.to_h.merge(metadata))
          else
            StateTransition.create!(
              subject: job, from_state: "closed", to_state: "closed", source: "system",
              event_name: "closure_reason_backfill", metadata:
            )
          end
        end
      end

      def closing_transition(job) = StateTransition.for_subject(job).where(to_state: "closed").recent.first

      def mapping_for(job, transition)
        mapper = MAPPERS[job.closure_reason]
        send(mapper, job, transition) if mapper
      end

      def map_pr_approved(job, _transition)
        [ legacy_pull_request_state(job) == :merged ? "pr_merged" : "pr_closed", [] ]
      end

      def map_no_changes(_job, _transition) = [ "not_needed", [] ]

      # A missing reason maps only on recorded evidence: the main-grader kind,
      # a landed SHA, or a reason captured when the Job was closed. Anything
      # else stays nil (examined, unmappable) rather than guessing an outcome.
      def map_missing(job, transition)
        return [ "main_grader", [] ] if job.main_grader?
        return [ "pr_merged", [] ] if job.landed_sha.present?

        recorded = recorded_reasons(job, transition)
        reason = recorded.find { |candidate| candidate != "cancelled" } || recorded.first
        [ reason, [] ] if reason
      end

      # "cancelled" is already canonical, so refining it is opportunistic.
      def map_cancelled(job, transition)
        return [ "duplicate", [ { "type" => "job", "id" => job.canonical_job_id } ] ] if job.canonical_job_id

        reason = recorded_reasons(job, transition).find { |candidate| candidate != "cancelled" }
        [ reason, [] ] if reason
      end

      def legacy_pull_request_state(job)
        return :merged if job.landed_sha.present?

        link = job.pr_links.find { |candidate| candidate.pr_number == job.pr_number }
        recorded = link&.metadata.to_h["pr_state"]
        return recorded.to_sym if recorded.in?(%w[merged closed])

        link ||= JobPrLink.new(job:, role: JobPrLink::ROLE_LOCAL, pr_number: job.pr_number)
        Steps::LinkedPullRequest.new(link:, repository: job.repository, user: job.user).resolve.state
      end

      # Registered reasons recorded when the Job was closed, most specific
      # source first: the closing transition, then a confirmed chat action.
      def recorded_reasons(job, transition)
        candidates = [ transition&.metadata.to_h["reason_key"], transition&.metadata.to_h["closure_reason"] ]
        action = ChatPendingAction.where(action: %w[cancel_job close_job], state: "confirmed")
          .where("JSON_EXTRACT(payload, '$.job_id') = ?", job.id).order(confirmed_at: :desc).first
        candidates.concat([ action&.payload.to_h["closure_reason"], action&.payload.to_h["reason"] ])
        candidates.filter_map { |candidate| Job::ClosureReason.find(Job::ClosureReason.normalize(candidate))&.reason }
      end

      def closure_provenance(transition)
        return { "actor_type" => "system", "via" => "backfill" } unless transition

        existing = transition.metadata.to_h
        {
          "actor_type" => existing["actor_type"] || (transition.user_id ? "human" : "system"),
          "actor_id" => existing["actor_id"] || transition.user_id,
          "via" => existing["via"] || transition.source
        }
      end
    end
  end
end
