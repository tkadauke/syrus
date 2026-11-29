require "yaml"

module Recovery
  # A read-only snapshot of the answers given by the recovery policy surfaces.
  # It deliberately does not reconcile the answers: disagreement is the data
  # this inventory exists to preserve until recovery declarations replace the
  # independent policies.
  class Matrix
    FIXTURE_PATH = Rails.root.join("spec/fixtures/recovery_matrix.yml")
    SYNTHETIC_TRIGGER_KIND = "initial"

    SyntheticStep = Data.define(:kind, :details)
    SyntheticWorkflow = Data.define(:trigger_kind, :work_unit, :chain_template)
    SyntheticContext = Data.define(:failed_step, :classification, :retry_available, :fresh_workflow_required) do
      def stop = {}
      def workflow = nil
      def retry_available? = retry_available
      def fresh_workflow_required? = fresh_workflow_required
      def evidence = {}
    end

    class << self
      def generate
        {
          "meta" => {
            "step_kinds" => Step::Kind.values.size,
            "failure_codes" => Problem::Kind.values.size,
            "synthetic_context" => {
              "trigger_kind" => SYNTHETIC_TRIGGER_KIND,
              "workspace_available" => true,
              "retry_budget_available" => true,
              "provider_session_available" => true,
              "alternate_provider_available" => true,
              "merge_train_failure_policy" => "restart",
              "merge_train_attempt" => 1
            }
          },
          "matrix" => Step::Kind.values.sort.to_h { |step_kind| [ step_kind, rows_for(step_kind) ] }
        }
      end

      def dump = YAML.dump(generate)

      private

      def rows_for(step_kind)
        Problem::Kind.values.sort.to_h do |failure_code|
          problem = Problem::Kind.fetch(failure_code)
          [ failure_code, answers(step_kind, problem) ]
        end
      end

      def answers(step_kind, problem)
        step_entry = Step::Kind.fetch(step_kind)
        {
          "recovery_decision" => recovery_decision(step_entry, problem),
          "retry_failed_step_enqueuer" => remediation(step_entry, problem),
          "auto_retry_job" => auto_retry(step_entry, problem),
          "repair_planner" => repair_plan(step_entry, problem),
          "lifecycle_in_place_retry" => lifecycle_retry(problem),
          "auto_retry_failure_classifier" => classifier(problem),
          "landing_merge_train" => landing_and_merge_train(step_entry, problem)
        }
      end

      # Exercise the panel's real ordered policy table with the smallest
      # context each policy consumes. Copy and record identifiers are omitted;
      # the matrix is concerned with the recovery answer.
      def recovery_decision(step_entry, problem)
        context = SyntheticContext.new(
          failed_step: Object.new,
          classification: problem.code,
          retry_available: true,
          fresh_workflow_required: problem.default_remediation == :restart_workflow
        )
        policy = RecoveryDecision::POLICIES
          .map(&:constantize)
          .map { |policy_class| policy_class.new(context) }
          .find(&:match?)
        decision = policy.decision
        { "action" => decision.recommended_action, "mode" => decision.mode }
      end

      # This calls the same resolver used by RetryFailedStepEnqueuer. The
      # initial-work definition is intentional: it captures today's common
      # retry-button answer, including its disagreement with problem defaults.
      def remediation(step_entry, problem)
        step = SyntheticStep.new(kind: step_entry.kind, details: { "failure_code" => problem.code })
        workflow = SyntheticWorkflow.new(trigger_kind: SYNTHETIC_TRIGGER_KIND, work_unit: nil, chain_template: [])
        answer = Remediation::Resolver.call(problem: Problem[problem.code], step: step, workflow: workflow)
        { "action" => answer.action.to_s, "source" => answer.source.to_s }
      end

      # Normalized observation of AutoRetryJob#perform_retry. Provider cases
      # precede RETRY_DISPATCH there; other failures start with the retry kind
      # selected from the canonical problem's remediation.
      def auto_retry(step_entry, problem)
        action =
          if problem.default_remediation == :restart_workflow || problem.code == ProviderAuthFailure::CLASSIFICATION
            "retry_workflow"
          elsif problem.code == ProviderContentRefusal::CLASSIFICATION
            "retry_failed_step_on_alternate_provider_fresh_session"
          elsif problem.retryable
            step_entry.agentic ? "resume_failed_step" : "retry_failed_step"
          else
            "none"
          end
        { "action" => action }
      end

      # Synthetic RetryableRunFailure inputs: healthy workspace and budget,
      # with a captured provider session for agentic steps.
      def repair_plan(step_entry, problem)
        action =
          if %w[rate_limited provider_usage_limit].include?(problem.code)
            "schedule_retry_after_rate_limit"
          elsif problem.default_remediation == :rebuild_unit || step_entry.rebuild_repair?
            "rebuild_merge_train"
          elsif !problem.retryable
            "operator_review_recovery"
          elsif step_entry.agentic
            "resume_failed_step"
          elsif step_entry.deterministic_idempotent_repair? || step_entry.publication_repair?
            "retry_failed_step"
          else
            "retry_workflow"
          end
        { "action" => action, "automatic" => !action.start_with?("operator_") }
      end

      def lifecycle_retry(problem)
        { "scheduled" => problem.retryable && AutoRetryAttempt::IN_PLACE_STEP_CLASSIFICATIONS.include?(problem.code) }
      end

      def classifier(problem)
        retryable = problem.retryable
        retryable = false if problem.code == ProviderAuthFailure::CLASSIFICATION
        # The synthetic context declares a usable alternate provider.
        retryable = true if problem.code == ProviderContentRefusal::CLASSIFICATION
        { "classification" => problem.code, "retryable" => retryable }
      end

      def landing_and_merge_train(step_entry, problem)
        landing = LandingFailureCode.from_problem(Problem[problem.code])
        {
          "landing_failure_code" => landing&.code,
          "merge_train_rung" => merge_train_rung(problem),
          "step_repair_semantics" => step_entry.repair_semantics.to_s
        }
      end

      # The synthetic context pins the compatibility default, rather than
      # reading mutable instance configuration into a repository fixture.
      def merge_train_rung(problem)
        return "restart" unless problem.retryable

        "restart"
      end
    end
  end
end
