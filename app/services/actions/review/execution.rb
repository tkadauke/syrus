module Actions
  module Review
    class Execution < Subject
      TYPE = "run"
      MODEL = Run
      GROUPS = %i[state].freeze
      KEYS = %w[stop_run resume retry_step diagnose copy_transcript copy_run_identifier download_artifact explain_failure override_outcome].freeze
      def self.scope(jobs) = super.includes(:step, :run_failure_classification)
      def step = record.step
      def revision = [ job_revision, record.entity_revision, step&.id, step&.entity_revision ].join(":")
      def label = "RUN-#{record.id} · #{step&.kind} · #{record.state}"

      def artifacts
        @artifacts ||= [
          ("transcript" if record.job_logs.exists?),
          ("agent_diff" if RunDiff.where(run_id: record.id).where.not(agent_diff: [ nil, "" ]).exists?),
          ("step_agent_diff" if RunDiff.where(run_id: record.id).where.not(step_agent_diff: [ nil, "" ]).exists?)
        ].compact
      end

      def commands
        rows = { "copy_run_identifier" => true, "copy_transcript" => artifacts.include?("transcript"),
          "download_artifact" => artifacts.any?, "explain_failure" => record.failed? && (record.run_failure_classification.present? || record.agent_summary.present? || artifacts.include?("transcript")) }
        return rows unless writable?

        rows["stop_run"] = record.running? && record.may_cancel?
        rows["diagnose"] = record.running? || record.queued?
        return rows unless step && latest&.id == step.workflow_id && step.latest_run == record && !job.closed?

        if step.failed? || step.kind == "review_panel_collect"
          rows["override_outcome"] = candidates.any? || @denial
        end
        return rows unless latest.failed?

        rows["resume"] = resume_status if repairs.resume_source_run == record
        if record.failed? && RetryFailedStepEnqueuer.failed_step_for(latest) == step && Recovery::Plan.for(latest).step == step
          rows["retry_step"] = status(repairs.retry_step)
        end
        rows
      end

      # Resume eligibility can try to reconcile stale ownership. Leave that to
      # the reconciler and withhold resume until ownership has settled.
      def resume_status
        ActiveRecord::Base.while_preventing_writes { status(repairs.resume_session) }
      rescue ActiveRecord::ReadOnlyError
        blocked(:active)
      end

      def candidates
        @candidates ||= begin
          head = Workflows::ImmutableReviewHeadBarrier.reviewed_head_sha(latest)
          available = WorkflowOutcomeOverrides::CandidateResolver.new(job).candidates do |denial|
            @denial = denial[:message] if denial[:step_id] == step.id
          end
          available.select do |candidate|
            candidate.step == step && candidate.gate_failure[:technically_overridable] &&
              candidate.gate_failure[:candidate_head_sha].present? &&
              (!head || candidate.gate_failure[:candidate_head_sha] == head) &&
              !WorkflowOutcomeOverrides::Authority.for_ui(user, job, candidate).deny?
          end
        end
      end

      def explanation
        classification = record.run_failure_classification
        [ classification&.diagnostic_summary, classification&.reason, classification&.classification, record.agent_summary,
          record.job_logs.reorder(sequence: :desc).limit(5).pluck(:chunk).reverse.join("\n").last(4000) ].compact_blank.uniq.join("\n\n")
      end

      def details(key = nil)
        retry_info = if key == "retry_step"
          decision = RecoveryDecision.for(job:, workflow: latest)
          { consequence: [ decision.headline, decision.explanation ].compact_blank.join("\n"),
            guidance: RetryJobs::Modes::FailedStep.guidance_required?(decision, workflow: latest) }
        end
        super.merge(retry_info || {}).merge(run_id: record.id, step_id: step&.id, workflow_id: step&.workflow_id,
          head: record.head_sha || job.head_sha, artifacts:, explanation: key == "explain_failure" ? explanation : nil,
          fingerprints: key == "override_outcome" ? candidates.map { |candidate| candidate.fingerprint.digest } : nil)
      end
    end
  end
end
