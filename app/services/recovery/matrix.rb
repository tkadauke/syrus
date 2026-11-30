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
    SyntheticClassification = Data.define(:classification, :retryable)
    SyntheticPlan = Data.define(:recommended_action, :automatic, :declaration) do
      def automatic? = automatic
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
          "lifecycle_in_place_retry" => lifecycle_retry(step_entry, problem),
          "auto_retry_failure_classifier" => classifier(problem),
          "landing_merge_train" => landing_and_merge_train(step_entry, problem)
        }
      end

      # Exercise the panel's real ordered policy table with the smallest
      # context each policy consumes. Copy and record identifiers are omitted;
      # the matrix is concerned with the recovery answer.
      def recovery_decision(step_entry, problem)
        plan_answer(step_entry, problem).slice("action", "mode")
      end

      # This calls the same resolver used by RetryFailedStepEnqueuer. The
      # initial-work definition is intentional: it captures today's common
      # retry-button answer, including its disagreement with problem defaults.
      def remediation(step_entry, problem)
        step = SyntheticStep.new(kind: step_entry.kind, details: { "failure_code" => problem.code })
        workflow = SyntheticWorkflow.new(trigger_kind: SYNTHETIC_TRIGGER_KIND, work_unit: nil, chain_template: [])
        answer = Remediation::Resolver.call(
          problem: Problem[problem.code], step:, workflow:,
          retry_policy: synthetic_retry_policy
        )
        answer = RetryFailedStepEnqueuer.normalize_declared_remediation(answer)
        { "action" => answer.action.to_s, "source" => answer.source.to_s }
      end

      # Normalized observation of AutoRetryJob#perform_retry. Provider cases
      # precede RETRY_DISPATCH there; other failures start with the retry kind
      # selected from the canonical problem's remediation.
      def auto_retry(step_entry, problem)
        retry_kind = if problem.retryable
          step_entry.agentic ? "resume_failed_step" : "failed_step"
        else
          "retry_workflow"
        end
        action = AutoRetryJob.dispatch_action(
          retry_kind:,
          failure_classification: problem.code,
          fresh_workflow_required: problem.default_remediation == :restart_workflow
        )
        retry_eligible = problem.retryable || problem.default_remediation == :restart_workflow || problem.code.in?(
          [ ProviderAuthFailure::CLASSIFICATION, ProviderContentRefusal::CLASSIFICATION ]
        )
        action = :none unless retry_eligible
        action = :retry_failed_step_on_alternate_provider_fresh_session if action == :retry_failed_step_on_alternate_provider
        { "action" => action.to_s }
      end

      # Synthetic RetryableRunFailure inputs: healthy workspace and budget,
      # with a captured provider session for agentic steps.
      def repair_plan(step_entry, problem)
        answer = plan_answer(step_entry, problem)
        plan = SyntheticPlan.new(
          recommended_action: answer.fetch("action"), automatic: answer.fetch("automatic"), declaration: nil
        )
        action = WorkEngine::RepairPlanner::Policies::RetryableRunFailure.action_for_plan(
          plan:, delayed_provider_retry: problem.code.in?([ "rate_limited", ProviderUsageLimit::CLASSIFICATION ]),
          retry_budget_available: true, retry_whole_workflow_safe: true, branch_rewritten: false,
          session_available: step_entry.agentic, workspace_available: true
        )
        { "action" => action.to_s, "automatic" => !action.to_s.start_with?("operator_") }
      end

      def lifecycle_retry(step_entry, problem)
        declaration = step_entry.handler_class.recovery_for(problem.code)
        plan = SyntheticPlan.new(
          recommended_action: nil, automatic: false,
          declaration: declaration.equal?(Steps::Base::UNDECLARED) ? nil : declaration
        )
        classification = SyntheticClassification.new(classification: problem.code, retryable: problem.retryable)
        step = SyntheticStep.new(kind: step_entry.kind, details: { "failure_code" => problem.code })
        { "scheduled" => Runs::LifecyclePropagation.in_place_retry_classification?(classification, step:, plan:) }
      end

      def plan_answer(step_entry, problem)
        declaration = step_entry.handler_class.recovery_for(problem.code)
        return { "action" => "operator_only", "mode" => "operator_only", "automatic" => false,
                 "declaration_action" => "fail" } if declaration.equal?(Steps::Base::UNDECLARED)
        unless synthetic_retry_policy.allows_recovery?(declaration.with, SyntheticStep.new(kind: step_entry.kind, details: {}))
          return { "action" => "operator_only", "mode" => "operator_only", "automatic" => false,
                   "declaration_action" => declaration.with.to_s }
        end

        action = declaration.with == :retry_step && declaration.session == :resume ? "resume" :
          Recovery::Plan::ACTIONS.fetch(declaration.with, "operator_only")
        mode = action == "fresh_implementation" ? "implementation" :
          (action.in?(%w[operator_only wait]) ? "operator_only" : "failed_step")
        { "action" => action, "mode" => mode, "automatic" => declaration.automatic,
          "declaration_action" => declaration.with.to_s }
      end

      def classifier(problem)
        result = AutoRetryFailureClassifier.declared_problem_result(
          problem: Problem[problem.code],
          alternate_provider_available: true
        )
        { "classification" => result.classification, "retryable" => result.retryable }
      end

      def synthetic_retry_policy
        @synthetic_retry_policy ||= WorkDefinitions.for(SYNTHETIC_TRIGGER_KIND).retry_policy
      end

      def landing_and_merge_train(step_entry, problem)
        landing = LandingFailureCode.from_problem(Problem[problem.code])
        {
          "landing_failure_code" => landing&.code,
          "merge_train_rung" => MergeTrainFailurePolicy.rung_name_for(
            config_determined: true,
            ladder: nil,
            instance_default: "restart",
            attempt_number: 1,
            retry_budget_limit: AutoRetryAttempt.retry_budget_limit_for(problem.code)
          ),
          "step_repair_semantics" => step_entry.repair_semantics.to_s
        }
      end
    end
  end
end
