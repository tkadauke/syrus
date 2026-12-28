module Recovery
  class Plan
    ACTIONS = {
      close_no_change: "close_no_change", abandon: "abandon",
      retry_step: "retry_fresh_session", resume_step: "resume", repair_with: "repair_with_guidance",
      restart_grade_loop: "restart_grade_loop", rerun_iteration: "rerun_unchanged", branch: "run_branch",
      rebuild_unit: "rebuild_unit", restart_workflow: "fresh_implementation", defer: "wait",
      escalate: "operator_only", fail: "operator_only", advance: "rerun_unchanged",
      skip: "operator_only", insert: "operator_only", preempt: "operator_only"
    }.freeze

    Result = Data.define(
      :kind, :recommended_action, :mode, :headline, :explanation, :guidance,
      :workflow, :step, :run, :problem_code, :declaration, :shape, :declared
    ) do
      def declared? = declared
      def operator_only? = recommended_action == "operator_only"

      # The plan is also the execution contract. Keep these predicates here so
      # operator and automatic callers cannot reconstruct subtly different
      # commands from the presentation action.
      def disable_session_resume?
        return declaration.session == :fresh if declaration.respond_to?(:session)

        recommended_action.in?(%w[retry_fresh_session repair_with_guidance restart_grade_loop rerun_unchanged run_branch rebuild_unit])
      end

      def restart_grade_loop? = recommended_action == "restart_grade_loop"
      def automatic? = declared && declaration.respond_to?(:automatic) && declaration.automatic
      def operator_review_step?
        step && Step::Kind.fetch(step.kind).repair_semantics == :operator_review
      rescue ArgumentError
        true
      end

      def evidence
        base = {
          source_workflow_id: workflow&.id, source_loop_id: step&.loop_id,
          source_step_id: step&.id, source_run_id: run&.id,
          source_revision: run&.head_sha.presence || workflow&.artifact("head_sha").presence,
          failure_classification: problem_code
        }.compact
        return base unless shape&.kind == "no_progress"

        stop = workflow.artifact(GraderLoopProgress::STOP_ARTIFACT_KEY).to_h
        base.merge(
          compared_iterations: stop.slice("previous_iteration", "current_iteration", "repeated_iteration"),
          measured_failure_identities: stop["failing_set"], rounds: stop["rounds"]
        ).compact
      end
    end

    Syrus::Metrics.declare do
      counter :recovery_undeclared_total,
              comment: "Terminal workflow recovery plans requiring an operator because no handler recovery was declared"
    end

    def self.for(workflow, step: nil, run: nil) = new(workflow, step:, run:).resolve

    def initialize(workflow, step: nil, run: nil)
      @workflow = workflow
      @explicit_step = step
      @explicit_run = run
    end

    def resolve
      if shape && !@explicit_step
        target = Shapes.target_for(workflow)
        return gated(shape, target, shape:) unless permitted?(shape, target)

        return from_shape(shape, target)
      end
      return undeclared("No recoverable step was found for this workflow.") unless failed_step

      declaration = recovery_declaration
      return undeclared("The failed step has no declared recovery for this problem.") if declaration.equal?(Steps::Base::UNDECLARED)

      target = handler.recovery_target_for(failed_step, target: declaration.target)
      return undeclared("The declared recovery target could not be resolved.") unless target
      return gated(declaration, target) unless permitted?(declaration, target)

      build_from_declaration(declaration, target)
    rescue ArgumentError, NameError => error
      undeclared("Recovery metadata is unavailable: #{error.message}")
    end

    private

    attr_reader :workflow

    def shape = @shape ||= Shapes.for(workflow)
    def failed_step
      return @explicit_step if @explicit_step
      return @failed_step if defined?(@failed_step)

      @failed_step = Workflows::StepPreloader.sorted(workflow.steps.where(state: "failed"), descending: true)
        .detect { |candidate| !candidate.retry_until_barrier_superseded? } ||
        RetryFailedStepEnqueuer.unstarted_retry_step_for(workflow) ||
        RetryFailedStepEnqueuer.failed_step_for(workflow)
    end
    def run = @explicit_run || (@run ||= RetryFailedStepEnqueuer.failure_evidence_run(failed_step))
    def problem_code = run&.run_failure_classification&.classification.presence || failed_step&.details.to_h["failure_code"].presence
    def handler = Step::Kind.recovery_handler_for(failed_step.kind)

    def recovery_declaration
      codes = [ run&.run_failure_classification&.classification, failed_step.details.to_h["failure_code"] ].compact_blank.uniq
      codes.each do |code|
        declaration = handler.recovery_for(code)
        return declaration unless declaration.equal?(Steps::Base::UNDECLARED)
      end
      Steps::Base::UNDECLARED
    end

    def from_shape(value, target)
      action = shape_action(value)
      shape_run = RetryFailedStepEnqueuer.failure_evidence_run(target)
      shape_explanation = if value.kind == "no_progress"
        workflow.artifact(GraderLoopProgress::STOP_ARTIFACT_KEY).to_h["explanation"].presence
      end
      Result.new(
        kind: value.kind, recommended_action: action, mode: mode_for(action),
        headline: value.copy["headline"], explanation: shape_explanation || value.copy["explanation"],
        guidance: value.guidance, workflow:, step: target, run: shape_run,
        problem_code:, declaration: nil, shape: value, declared: true
      )
    end

    def shape_action(value)
      return "answer_question" if value.kind == "blocked"
      return "operator_only" if value.kind == "not_latest" || value.action.in?(%i[escalate fail])

      ACTIONS.fetch(value.action, "operator_only")
    end

    def build_from_declaration(value, target)
      action = value.with == :retry_step && value.session == :resume ? "resume" : ACTIONS.fetch(value.with, "operator_only")
      copy = value.copy.to_h
      Result.new(
        kind: value.code, recommended_action: action, mode: mode_for(action),
        headline: copy["headline"] || action.humanize,
        explanation: copy["explanation"] || "The declared recovery is to #{action.humanize(capitalize: false)}.",
        guidance: value.guidance, workflow:, step: target, run:, problem_code:,
        declaration: value, shape: nil, declared: true
      )
    end

    def permitted?(declaration, target)
      return false unless automatic_reexecution_permitted?(declaration)

      policy = workflow.work_definition.retry_policy
      return true if in_place_rerun_permitted?(policy, declaration)
      return policy.allows_recovery?(declaration.with, target) if policy.respond_to?(:allows_recovery?)

      false
    end

    def automatic_reexecution_permitted?(declaration)
      return true unless declaration.respond_to?(:automatic) && declaration.automatic
      return false unless failed_step

      Step::Kind.fetch(failed_step.kind).repair_semantics != :operator_review
    rescue ArgumentError
      false
    end

    # The same in-place rerun Runs::LifecyclePropagation schedules: an
    # automatic retry_step / rerun_iteration / defer declaration for a Step
    # kind whose repair is deterministic and idempotent.
    def in_place_rerun_permitted?(policy, declaration)
      return false unless policy.respond_to?(:allows_in_place_rerun?) && policy.allows_in_place_rerun?
      return false unless declaration.respond_to?(:in_place?) && declaration.in_place?
      return false unless failed_step

      Step::Kind.fetch(failed_step.kind).deterministic_idempotent_repair?
    rescue ArgumentError
      false
    end

    def gated(declaration, target, shape: nil)
      undeclared(
        "The work definition requires an operator to choose how this recovery proceeds.",
        kind: declaration.code, step: target, declaration:, shape:, record_metric: false
      )
    end

    def undeclared(explanation, kind: "undeclared", step: failed_step, declaration: nil, shape: nil, record_metric: true)
      Syrus::Metrics.counter(:syrus_recovery_undeclared_total).increment if record_metric
      Result.new(
        kind:, recommended_action: "operator_only", mode: "operator_only",
        headline: "Operator decision needed", explanation:, guidance: :required,
        workflow:, step:, run:, problem_code:, declaration:, shape:, declared: false
      )
    end

    def mode_for(action)
      return "implementation" if action == "fresh_implementation"
      return "operator_only" if action.in?(%w[operator_only wait])

      "failed_step"
    end
  end
end
