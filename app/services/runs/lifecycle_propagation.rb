module Runs
  class LifecyclePropagation
    def self.in_place_retry_classification?(classification, step: nil, run: nil)
      return false unless classification.retryable && step

      declaration = Step::Kind.recovery_handler_for(step.kind).recovery_for(classification.classification)
      return false if declaration.equal?(Steps::Base::UNDECLARED) || !declaration.in_place?
      # A collect that failed only because its graders hit infrastructure would
      # rerun against the same failed graders and fail again at once. Let it
      # fail: the failed-step retry runs the graders themselves.
      return false if step.respond_to?(:details) && step.details.to_h[Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY] == true

      # A retry-until loop owns iteration recovery. Let its collector observe
      # the failed member and decide whether to regrade, repair, or stop;
      # intercepting the failure here bypasses repeated-timeout escalation.
      !(declaration.target == :iteration && step.respond_to?(:loop_id) && step.loop_id.present?)
    end

    def self.cancelled!(run) = new(run).cancelled!
    def self.failed!(run) = new(run).failed!
    def self.cascade_failure!(run) = new(run).cascade_failure!
    def self.succeeded!(run) = new(run).succeeded!
    def self.terminal!(run) = new(run).terminal!
    def self.state_changed!(run) = new(run).state_changed!
    def self.wake_workflow_admission!(run) = new(run).wake_workflow_admission!

    def initialize(run)
      @run = run
    end

    # Operator-initiated stop: when a Run is cancelled mid-flight via the Stop
    # button, the chain can't continue. Cascade the cancel up to the Step and
    # Workflow so the whole burst goes terminal and the Workflow cleanup path
    # runs.
    def cancelled!
      request_live_process_kill!
      return unless step

      if step.may_cancel?
        step.cancel!
        step.save!
      end
      return unless step.reload.cancelled?

      workflow = step.workflow
      return unless workflow.may_cancel?

      workflow.cancel!
      workflow.save!
    end

    def failed!
      refresh_resource_summary_after_completion!
      classify_failure!
      record_worker_environment_gap!
      cascade_failure_to_step!
      record_provider_failure_evidence!
      broadcast_provider_availability_after_failure!
    end

    # The Step half of failed!, for a caller completing a cascade a lock wait
    # interrupted after the Run's failure committed.
    def cascade_failure!
      cascade_failure_to_step!
    end

    def succeeded!
      clear_stale_failure_evidence!
      clear_worker_environment_gaps!
      record_provider_success_evidence!
      broadcast_provider_availability_after_success!
    end

    def terminal!
      refresh_resource_summary_after_completion!
      wake_workflow_admission!
    end

    def wake_workflow_admission!
      wake_workflow_admission_after_completion!
    end

    def state_changed!
      WorkflowActivity.run_state_changed!(run)
    end

    private

    attr_reader :run

    delegate :step, :job, :user, :user_id, :agent_provider, :agent_outcome,
             :run_failure_classification, :run_diagnostic, :finished_at,
             :workflow_id, :job_id, to: :run

    def request_live_process_kill!
      run.spawned_processes.running.find_each do |process|
        process.request_kill!
      end
    rescue StandardError => e
      Rails.logger.warn("[Run##{run.id}] failed to request spawned process kill after cancellation: #{e.class}: #{e.message}")
    end

    def cascade_failure_to_step!
      return unless step
      return if scheduled_in_place_step_retry?

      if step.may_fail?
        step.fail!
        step.save!
      end
      StepDispatcher.fail_from(step.reload) if step.failed?
    end

    def scheduled_in_place_step_retry?
      classification = RunFailureClassifier.classify(run)
      return false unless in_place_retry_classification?(classification)
      return false unless Step::Kind.fetch(step.kind).deterministic_idempotent_repair?
      return false if step.kind.in?(Run::NON_IDEMPOTENT_IN_PLACE_RETRY_STEP_KINDS)

      workflow = step.workflow
      return false unless workflow

      attempt = nil
      workflow.with_lock do
        workflow.reload(lock: true)
        return false if workflow.auto_retry_attempts.unskipped.where(run: run).exists?

        attempt_number = [
          prior_in_place_step_attempts(workflow, classification.classification),
          prior_in_place_step_failures(classification.classification)
        ].max + 1
        return false if attempt_number > in_place_step_retry_limit(classification.classification)

        scheduled_at = Time.current + in_place_step_retry_delay(attempt_number, classification.classification)

        attempt = AutoRetryAttempt.create!(
          job: job,
          workflow: workflow,
          run: run,
          agent_provider: run.agent_provider.presence || workflow.agent_provider || job.agent_provider,
          failure_classification: classification.classification,
          retry_kind: "failed_step",
          attempt_number: attempt_number,
          scheduled_at: scheduled_at
        )
      end

      WorkUnits::AutoRetryBackoff.record!(attempt)
      # An attempt the queue did not accept is skipped: fail the Step normally
      # instead of holding it for a retry nothing will run (F171).
      return false unless attempt.enqueue_retry_job!(wait_until: attempt.scheduled_at)

      Rails.logger.info(
        "[Run##{run.id}] #{classification.classification} in-place step retry " \
        "#{attempt.attempt_number}/#{in_place_step_retry_limit(classification.classification)}: " \
        "scheduled auto-retry attempt #{attempt.id} for step #{step.id} (#{step.kind}) at #{attempt.scheduled_at.iso8601}"
      )
      true
    rescue StandardError => e
      Rails.logger.warn("[Run##{run.id}] in-place step retry scheduling failed: #{e.class}: #{e.message}")
      false
    end

    def in_place_retry_classification?(classification)
      self.class.in_place_retry_classification?(classification, step:, run:)
    end

    def in_place_step_retry_limit(classification)
      return Run::WORKER_DIED_STEP_MAX_RETRIES if classification == AutoRetryAttempt::WORKER_DIED_CLASSIFICATION

      AutoRetryAttempt::MAX_ATTEMPTS
    end

    # No backoff for a lost worker or an unprovisioned one: the retry goes to
    # a different worker, so waiting buys nothing.
    IMMEDIATE_IN_PLACE_RETRY_CLASSIFICATIONS = [
      AutoRetryAttempt::WORKER_DIED_CLASSIFICATION,
      AutoRetryAttempt::WORKER_ENVIRONMENT_MISSING_CLASSIFICATION
    ].freeze

    def in_place_step_retry_delay(attempt_number, classification)
      backoff = classification.in?(IMMEDIATE_IN_PLACE_RETRY_CLASSIFICATIONS) ? 0.seconds : AutoRetryAttempt::BACKOFFS.fetch(attempt_number - 1)
      backoff + (run.id % (Run::WORKER_DIED_STEP_RETRY_JITTER_SECONDS + 1)).seconds
    end

    def prior_in_place_step_failures(classification)
      step.runs
        .where.not(id: run.id)
        .where(state: "failed")
        .joins(:run_failure_classification)
        .where(run_failure_classifications: { classification: classification })
        .count
    end

    def prior_in_place_step_attempts(workflow, classification)
      AutoRetryAttempt.budget_scope_for(
        job: job,
        agent_provider: run.agent_provider.presence || workflow.agent_provider || job.agent_provider,
        failure_classification: classification
      ).where(run_id: step.runs.select(:id)).count
    end

    def classify_failure!
      @failure_classification_record = RunFailureClassifier.persist!(run)
    rescue StandardError => e
      Rails.logger.warn("[RunFailureClassifier] failed for Run ##{run.id}: #{e.class}: #{e.message}")
      nil
    end

    # The worker this Run failed on lacks a system dependency the repository's
    # setup needs. Recorded before the failure cascades, so the in-place retry
    # it schedules is already placed away from that worker (RunQueueResolver).
    def record_worker_environment_gap!
      return unless failure_classification_record&.classification == AutoRetryAttempt::WORKER_ENVIRONMENT_MISSING_CLASSIFICATION

      WorkerEnvironmentGap.record_from_run!(run, problem_evidence: run_diagnostic&.problem_evidence)
    rescue StandardError => e
      Rails.logger.warn("[Run##{run.id}] failed to record worker environment gap: #{e.class}: #{e.message}")
      nil
    end

    # A setup that just installed on this worker proves the worker has what
    # this repository needs, whatever an earlier failure recorded.
    GAP_CLEARING_STEP_KINDS = %w[prepare].freeze

    def clear_worker_environment_gaps!
      targets = succeeded_prepare_targets
      return unless step&.kind.in?(GAP_CLEARING_STEP_KINDS) || targets.any?

      hostname = WorkerEnvironmentGap.failure_hostname(run)
      return if hostname.blank?

      if step.kind.in?(GAP_CLEARING_STEP_KINDS)
        WorkerEnvironmentGap.clear!(hostname: hostname, repository_id: job&.repository_id)
      else
        WorkerEnvironmentGap.clear!(hostname: hostname, repository_id: job&.repository_id, prepare_targets: targets)
      end
    rescue StandardError => e
      Rails.logger.warn("[Run##{run.id}] failed to clear worker environment gaps: #{e.class}: #{e.message}")
      nil
    end

    # The prepare targets a succeeded grader ran on this worker.
    def succeeded_prepare_targets
      Array(step&.details.to_h["prepare_targets"]).filter_map { |target| target.to_h["target_label"].presence }
    end

    def clear_stale_failure_evidence!
      run_failure_classification&.destroy!
      run_diagnostic&.destroy!
      @failure_classification_record = nil
    rescue StandardError => e
      Rails.logger.warn("[Run##{run.id}] failed to clear stale failure evidence after success: #{e.class}: #{e.message}")
      nil
    end

    def record_provider_failure_evidence!
      return unless step.nil? || step.agentic?

      text = [
        agent_outcome,
        failure_classification_record&.classification,
        run_diagnostic&.error_class,
        run_diagnostic&.error_message
      ].compact.join(" ")
      if failure_classification_record&.classification == "provider_auth_expired"
        ProviderAvailabilityEvidence.record_invocation_auth_error!(
          run: run,
          message: text,
          observed_at: finished_at || Time.current
        )
        return
      end

      # Without this the fault leaves no trace availability can see, so
      # nothing marks the provider unusable and routing keeps sending every
      # run back into a refusal it cannot recover from.
      if failure_classification_record&.classification == ProviderModelUnsupported::CLASSIFICATION ||
          agent_outcome.to_s == ProviderModelUnsupported::OUTCOME
        ProviderAvailabilityEvidence.record_invocation_model_unsupported!(
          run: run,
          # A blank model means the provider CLI chose its default; that is
          # recorded as no model, never guessed from the message text.
          model: run.model.presence,
          message: text,
          observed_at: finished_at || Time.current
        )
        return
      end

      if agent_outcome.to_s.in?(ProviderRateLimitEvidence::OUTCOMES) || explicit_rate_limited_classification?
        ProviderAvailabilityEvidence.record_invocation_rate_limit!(
          run: run,
          message: text,
          observed_at: finished_at || Time.current
        )
        return
      end

      return unless ProviderUsageLimit.for_run?(run, text)

      ProviderAvailabilityEvidence.record_invocation_usage_limit!(
        run: run,
        model: ProviderUsageLimit.extract_model(text, run: run),
        message: text,
        observed_at: finished_at || Time.current
      )
    rescue StandardError => e
      Rails.logger.warn("[ProviderAvailabilityEvidence] failed to record provider failure for Run ##{run.id}: #{e.class}: #{e.message}")
      nil
    end

    def record_provider_success_evidence!
      return unless agent_provider == "codex"
      return unless step.nil? || step.agentic?

      ProviderAvailabilityEvidence.record_codex_success!(
        user: user,
        provider_account: run.provider_account,
        source: "run_success",
        model: ProviderAvailabilityEvidence.codex_configured_model,
        run: run,
        observed_at: finished_at || Time.current,
        details: {
          outcome: agent_outcome,
          workflow_id: workflow_id,
          job_id: job_id,
          step_kind: step&.kind
        }
      )
    rescue StandardError => e
      Rails.logger.warn("[ProviderAvailabilityEvidence] failed to record Codex success for Run ##{run.id}: #{e.class}: #{e.message}")
      nil
    end

    def broadcast_provider_availability_after_failure!
      return if agent_provider.blank?

      availability = App::ProviderAvailability.broadcast_changed(user: user, provider: agent_provider, provider_account: run.provider_account)
      retry_after = availability&.dig(:retry_after)
      if retry_after.present?
        ProviderAvailabilityBroadcastJob
          .set(wait_until: Time.zone.parse(retry_after))
          .perform_later(user_id, agent_provider, run.provider_account_id)
      end
    rescue StandardError => e
      Rails.logger.warn("[ProviderAvailability] failed to broadcast for Run ##{run.id}: #{e.class}: #{e.message}")
      nil
    end

    def broadcast_provider_availability_after_success!
      return if agent_provider.blank?

      App::ProviderAvailability.broadcast_changed(user: user, provider: agent_provider, provider_account: run.provider_account)
    rescue StandardError => e
      Rails.logger.warn("[ProviderAvailability] failed to broadcast success for Run ##{run.id}: #{e.class}: #{e.message}")
      nil
    end

    def refresh_resource_summary_after_completion!
      RunResourceSummary.refresh_for(run)
      run.association(:run_resource_summary).reset if run.association_cached?(:run_resource_summary)
    end

    def failure_classification_record
      @failure_classification_record || run_failure_classification
    end

    def explicit_rate_limited_classification?
      return false unless failure_classification_record&.classification == "rate_limited"

      Array(failure_classification_record.classifier_inputs&.fetch("job_log_kinds", [])).include?("rate_limited")
    end

    def wake_workflow_admission_after_completion!
      WorkflowAdmissionCapacityWakeupJob.perform_later if WorkflowAdmissionCapacityWakeup.deferred_sleepers_exist?
    rescue StandardError => e
      Rails.logger.warn("[WorkflowAdmissionCapacityWakeup] failed to enqueue after Run ##{run.id}: #{e.class}: #{e.message}")
      nil
    end
  end
end
