module App
  class RetryState
    CLASSIFICATION_KEYS = %w[
      failure_classification
      failure_classification_label
      classification
      classification_label
      failure_reason
    ].freeze
    RETRYABLE_KEYS = %w[failure_retryable retryable auto_retryable].freeze
    NEXT_RETRY_KEYS = %w[next_auto_retry_at auto_retry_at auto_retry_scheduled_at retry_at].freeze
    ATTEMPT_KEYS = %w[retry_attempt_count auto_retry_attempt_count retry_attempt attempts_used].freeze
    BUDGET_KEYS = %w[retry_budget_remaining auto_retry_budget_remaining retries_remaining budget_remaining].freeze
    EXHAUSTED_KEYS = %w[auto_retry_exhausted retry_exhausted retries_exhausted].freeze
    CIRCUIT_KEYS = %w[provider_circuit_open circuit_open provider_retry_delayed].freeze
    DELAYED_UNTIL_KEYS = %w[provider_circuit_until retry_delayed_until delayed_until circuit_open_until].freeze
    DELAY_REASON_KEYS = %w[retry_delay_reason provider_circuit_reason circuit_reason delay_reason].freeze

    UNSET = Object.new.freeze

    def self.for(job, latest_workflow: UNSET, latest_workflow_is_latest: UNSET, latest_run: UNSET,
                 latest_run_diagnostic: UNSET, any_active_run: UNSET)
      new(
        job,
        latest_workflow: latest_workflow,
        latest_workflow_is_latest: latest_workflow_is_latest,
        latest_run: latest_run,
        latest_run_diagnostic: latest_run_diagnostic,
        any_active_run: any_active_run
      ).as_json
    end

    def initialize(job, latest_workflow: UNSET, latest_workflow_is_latest: UNSET, latest_run: UNSET,
                   latest_run_diagnostic: UNSET, any_active_run: UNSET)
      @job = job
      @latest_workflow_override = latest_workflow
      @latest_workflow_is_latest_override = latest_workflow_is_latest
      @latest_run_override = latest_run
      @latest_run_diagnostic_override = latest_run_diagnostic
      @any_active_run_override = any_active_run
    end

    def as_json
      {
        classification: classification,
        classification_label: classification_label,
        retryable: retryable?,
        next_auto_retry_at: iso8601(next_auto_retry_at),
        retry_attempt_count: retry_attempt_count,
        retry_budget_remaining: retry_budget_remaining,
        retry_budget: retry_budget,
        auto_retry_exhausted: auto_retry_exhausted?,
        provider_circuit_open: provider_circuit_open?,
        retry_delayed_until: iso8601(retry_delayed_until),
        retry_delay_reason: retry_delay_reason,
        retry_blocker: retry_blocker&.as_json,
        retry_unavailable_message: retry_unavailable_message,
        state_label: state_label
      }
    end

    private

    attr_reader :job

    def latest_workflow
      return job.latest_workflow if @latest_workflow_override.equal?(UNSET)

      @latest_workflow_override
    end

    def latest_run
      return job.current_run if @latest_run_override.equal?(UNSET)

      @latest_run_override
    end

    def latest_run_diagnostic
      return latest_failed_run&.run_diagnostic if @latest_run_diagnostic_override.equal?(UNSET)

      @latest_run_diagnostic_override
    end

    def latest_failed_workflow
      @latest_failed_workflow ||= begin
        workflow = latest_workflow
        workflow if workflow&.failed?
      end
    end

    def latest_failed_run
      @latest_failed_run ||= begin
        run = latest_run
        run if run&.failed?
      end
    end

    def artifacts
      @artifacts ||= latest_failed_workflow&.artifacts.to_h
    end

    def classification
      @classification ||= begin
        explicit = first_present(CLASSIFICATION_KEYS - [ "failure_reason" ])&.to_s&.presence
        explicit ||
          ("non_retryable_failure" if non_retryable_failure?) ||
          first_present([ "failure_reason" ])&.to_s&.presence
      end
    end

    def classification_label
      classification&.tr("_", " ")&.capitalize || "Unclassified"
    end

    def retryable?
      # A stored flag is classification evidence only: it can withhold Retry
      # but never grants it past the executor's own checks below.
      return false if boolean_value(first_present(RETRYABLE_KEYS)) == false
      workflow = latest_failed_workflow
      return false unless workflow
      retry_available = if @latest_workflow_is_latest_override.equal?(UNSET)
        workflow.retry_available?
      else
        workflow.retry_available?(latest_for_job: @latest_workflow_is_latest_override)
      end
      return false unless retry_available
      return false if auto_retry_exhausted?
      return false if non_retryable_failure?
      return false unless job.open? && !any_active_run?
      return false if retry_blocker
      return false if retry_unavailable_message

      true
    end

    # The executor's own preflight, so the UI cannot offer a retry the
    # executor refuses because other work is active on the Job.
    def retry_blocker
      return @retry_blocker if defined?(@retry_blocker)

      @retry_blocker = (RetryFailedStepEnqueuer.preflight(workflow: latest_failed_workflow) if latest_failed_workflow)
    end

    # The executor's own resume check for the failed step, when the failed
    # step cannot be resumed in place the executor refuses the retry.
    def retry_unavailable_message
      return @retry_unavailable_message if defined?(@retry_unavailable_message)

      @retry_unavailable_message = begin
        workflow = latest_failed_workflow
        step = workflow && RetryFailedStepEnqueuer.failed_step_for(workflow)
        if workflow && step.nil?
          "No failed step to retry."
        elsif step
          eligibility = RetryFailedStepEnqueuer.resume_eligibility(workflow: workflow, failed_step: step)
          eligibility.message unless eligibility.eligible?
        end
      end
    end

    def next_auto_retry_at
      time_value(first_present(NEXT_RETRY_KEYS))
    end

    def any_active_run?
      if @any_active_run_override.equal?(UNSET)
        WorkUnits::TerminalWorkflowSync.for_job(job)
        return job.reload.active_runtime_work?
      end

      @any_active_run_override
    end

    def retry_attempt_count
      integer_value(first_present(ATTEMPT_KEYS)) || latest_failed_workflow&.failure_count || job.failure_count || 0
    end

    def retry_budget_remaining
      explicit = integer_value(first_present(BUDGET_KEYS))
      return explicit if explicit

      [ retry_budget - retry_attempt_count, 0 ].max
    end

    def retry_budget
      @retry_budget ||= AppSetting.max_job_failures
    end

    def auto_retry_exhausted?
      explicit = boolean_value(first_present(EXHAUSTED_KEYS))
      return explicit unless explicit.nil?

      job.closure_reason == "too_many_failures" || retry_attempt_count >= retry_budget
    end

    def provider_circuit_open?
      boolean_value(first_present(CIRCUIT_KEYS)) || retry_delayed_until.present?
    end

    def retry_delayed_until
      time_value(first_present(DELAYED_UNTIL_KEYS))
    end

    def retry_delay_reason
      first_present(DELAY_REASON_KEYS)&.to_s&.presence
    end

    def state_label
      return "Auto-retry exhausted" if auto_retry_exhausted?
      return "Provider circuit open" if provider_circuit_open?
      return "Retry scheduled" if next_auto_retry_at
      return "Retryable failure" if retryable?
      return "Waiting for operator" if latest_failed_workflow || latest_failed_run

      "No failure"
    end

    # The UI's "is this retryable" label comes from structured signals only: a
    # declared Problem, else the run's stored failure classification. Failure
    # text is never consulted; a failure with neither is not called
    # non-retryable here.
    def non_retryable_failure?
      return @non_retryable_failure if defined?(@non_retryable_failure)

      declared = Problem.resolve(latest_run_diagnostic&.problem_code)
      stored = latest_failed_run&.run_failure_classification
      @non_retryable_failure =
        if declared
          !declared.retryable?
        elsif stored && stored.classification != RunFailureClassifier::UNCLASSIFIED
          !stored.retryable?
        else
          false
        end
    end

    def first_present(keys)
      keys.each do |key|
        value = artifacts[key]
        return value unless value.nil? || (value.respond_to?(:blank?) && value.blank?)
      end
      nil
    end

    def boolean_value(value)
      case value
      when true, false then value
      when "true", "1", 1 then true
      when "false", "0", 0 then false
      end
    end

    def integer_value(value)
      Integer(value, exception: false)
    end

    def time_value(value)
      return value if value.respond_to?(:iso8601)
      return if value.blank?

      Time.zone.parse(value.to_s)
    rescue ArgumentError
      nil
    end

    def iso8601(value)
      value&.iso8601
    end
  end
end
