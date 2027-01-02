module Actions
  module Review
    class Execution < Subject
      TYPE = "run"
      MODEL = Run
      READ_ONLY = %w[copy_transcript copy_run_identifier download_artifact explain_failure].freeze
      KEYS = %w[stop_run resume retry_step diagnose copy_transcript copy_run_identifier download_artifact explain_failure override_outcome].freeze
      def self.scope(jobs) = super.includes(:step, :run_failure_classification)
      def step = record.step
      def revision = [ job_revision, record.entity_revision, step&.id, step&.entity_revision ].join(":")
      def label = "RUN-#{record.id} · #{step&.kind} · #{record.state}"

      def evidence = @batch || (@evidence ||= Batch.new(self.class, [ record ]))
      def artifacts = evidence.artifacts(record)

      def self.picker_scope(jobs, key)
        runs = scope(jobs)
        if key.in?(%w[resume retry_step override_outcome])
          latest = latest_workflows(jobs)
          latest = latest.where(state: "failed") unless key == "override_outcome"
          runs = runs.where(step_id: Step.where(workflow_id: latest.select(:id)).select(:id))
        end
        filters = {
          "copy_transcript" => -> { runs.where(id: JobLog.select(:run_id)) },
          "download_artifact" => lambda {
            diffs = RunDiff.where.not(agent_diff: [ nil, "" ]).or(RunDiff.where.not(step_agent_diff: [ nil, "" ]))
            runs.where(id: JobLog.select(:run_id)).or(runs.where(id: diffs.select(:run_id)))
          },
          "stop_run" => -> { runs.where(state: "running") },
          "diagnose" => -> { runs.active },
          "explain_failure" => -> { runs.where(state: "failed") },
          "retry_step" => -> { runs.where(state: "failed") },
          "resume" => -> { runs.where(id: ProviderSession.select(:run_id)) }
        }
        filters.fetch(key, -> { runs }).call
      end

      def commands(keys = KEYS)
        rows = {}
        rows["copy_run_identifier"] = true if keys.include?("copy_run_identifier")
        rows["copy_transcript"] = evidence.transcript?(record) if keys.include?("copy_transcript")
        rows["download_artifact"] = artifacts.any? if keys.include?("download_artifact")
        if keys.include?("explain_failure")
          rows["explain_failure"] = record.failed? && (record.run_failure_classification.present? || record.agent_summary.present? || evidence.transcript?(record))
        end
        return rows if (keys - READ_ONLY).empty? || !writable?

        rows["stop_run"] = record.running? && record.may_cancel? if keys.include?("stop_run")
        rows["diagnose"] = record.running? || record.queued? if keys.include?("diagnose")
        return rows unless keys.intersect?(%w[resume retry_step override_outcome])
        return rows unless step && !job.closed? && latest&.id == step.workflow_id
        return rows unless @batch ? @batch.latest_run?(record) : step.latest_run == record

        if keys.include?("override_outcome") && (step.failed? || Workflows::ImmutableReviewHeadBarrier.effective_review_kind(step))
          rows["override_outcome"] = candidates.any? || @denial
        end
        return rows unless latest.failed?

        rows["resume"] = resume_status if keys.include?("resume") && repairs.resume_source_run == record
        if keys.include?("retry_step") && record.failed? && RetryFailedStepEnqueuer.failed_step_for(latest) == step && Recovery::Plan.for(latest).step == step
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
          head: record.head_sha || job.head_sha, artifacts: key == "download_artifact" ? artifacts : [],
          explanation: key == "explain_failure" ? explanation : nil,
          fingerprints: key == "override_outcome" ? candidates.map { |candidate| candidate.fingerprint.digest } : nil)
      end
    end
  end
end
