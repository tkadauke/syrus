module Recovery
  # Workflow-level recovery outcomes. Unlike handler declarations these are
  # properties of an attempt as a whole, so they resolve a Workflow rather
  # than a failed Step.
  module Shapes
    Shape = Data.define(:kind, :action, :target, :guidance, :copy) do
      def initialize(kind:, action:, target:, guidance:, copy:)
        raise ArgumentError, "unknown remediation=#{action.inspect}" unless Problem::Kind::REMEDIATIONS.include?(action.to_sym)

        super(
          kind: kind.to_s.freeze,
          action: action.to_sym,
          target: target.to_sym,
          guidance: guidance.to_sym,
          copy: Steps::Base::RecoveryDeclarations.deep_freeze(copy)
        )
        freeze
      end

      def code = kind
      def with = action
    end

    class Base
      class << self
        attr_reader :shape

        def declares(kind, action:, target:, guidance:, headline:, explanation:)
          @shape = Shape.new(
            kind:, action:, target:, guidance:,
            copy: { "headline" => headline, "explanation" => explanation }
          )
        end

        def match?(_workflow) = false
        def declaration_for(_workflow) = shape
        def failure_reason(workflow) = workflow.failure_reason.presence || workflow.artifact("failure_reason")
        def target_step(workflow) = RetryFailedStepEnqueuer.failed_step_for(workflow)
      end
    end

    class CleanedUp < Base
      declares :cleaned_up, action: :restart_workflow, target: :workflow, guidance: :none,
        headline: "The workflow workspace was cleaned up",
        explanation: "Start a fresh workflow because this attempt can no longer be resumed in place."

      def self.match?(workflow) = workflow.cleaned_up_at.present?
    end

    class NotLatest < Base
      declares :not_latest, action: :fail, target: :workflow, guidance: :none,
        headline: "A newer workflow supersedes this attempt",
        explanation: "Recover the latest workflow instead of changing an obsolete attempt."

      def self.match?(workflow) = !workflow.latest_for_job?
    end

    class Blocked < Base
      declares :blocked, action: :resume_step, target: :blocked_step, guidance: :required,
        headline: "The agent needs an answer",
        explanation: "Answer the agent's question, then resume the blocked step in the same session."

      def self.match?(workflow)
        workflow.blocked? && workflow.artifact("cannot_proceed").present?
      end

      def self.target_step(workflow)
        Workflows::StepPreloader.sorted(workflow.steps.where(state: "blocked"), descending: true).first
      end
    end

    class StrandedStep < Base
      declares :stranded_step, action: :resume_step, target: :stranded_step, guidance: :none,
        headline: "A cancelled retry left its step queued",
        explanation: "Resume the queued step using the failed run that preceded the cancelled retry."

      def self.match?(workflow)
        RetryFailedStepEnqueuer.unstarted_retry_step_for(workflow).present?
      end

      def self.target_step(workflow) = RetryFailedStepEnqueuer.unstarted_retry_step_for(workflow)
    end

    class NoProgress < Base
      declares :no_progress, action: :repair_with, target: :loop_start, guidance: :required,
        headline: "The repair loop made no progress",
        explanation: "Provide new guidance before repairing from the start of the loop."

      def self.match?(workflow)
        failure_reason(workflow) == GraderLoopProgress::NO_PROGRESS_REASON ||
          workflow.artifact(GraderLoopProgress::STOP_ARTIFACT_KEY).present?
      end
    end

    class LandingRepairExhausted < Base
      VARIANTS = {
        "landing_repair_budget_exhausted" => Shape.new(
          kind: :landing_repair_budget_exhausted, action: :repair_with, target: :loop_start, guidance: :required,
          copy: { "headline" => "The landing repair budget was exhausted",
                  "explanation" => "Provide new guidance before starting another landing repair loop." }
        ),
        "landing_repair_no_progress_exhausted" => Shape.new(
          kind: :landing_repair_no_progress_exhausted, action: :repair_with, target: :loop_start, guidance: :required,
          copy: { "headline" => "Landing repairs stopped making progress",
                  "explanation" => "Provide different guidance before starting another landing repair loop." }
        ),
        "landing_repair_flaky_retry_exhausted" => Shape.new(
          kind: :landing_repair_flaky_retry_exhausted, action: :rerun_iteration, target: :iteration, guidance: :none,
          copy: { "headline" => "Landing checks remained flaky",
                  "explanation" => "Rerun the current landing iteration without spending another repair attempt." }
        )
      }.freeze

      def self.match?(workflow) = VARIANTS.key?(failure_reason(workflow))
      def self.declaration_for(workflow) = VARIANTS.fetch(failure_reason(workflow))
    end

    class LoopExhausted < Base
      declares :loop_exhausted, action: :restart_grade_loop, target: :loop_start, guidance: :required,
        headline: "The grader repair loop was exhausted",
        explanation: "Provide new guidance and restart the existing grade loop without resetting the workflow."

      def self.match?(workflow) = failure_reason(workflow) == StepDispatcher::LOOP_EXHAUSTED_AFTER_GRADER_FAILURE
    end

    class ReviewBudgetExhausted < Base
      declares :review_budget_exhausted, action: :escalate, target: :review_gate, guidance: :required,
        headline: "A required review exhausted its budget",
        explanation: "Inspect the remaining review finding and decide whether to repair or override it."

      def self.match?(workflow)
        workflow.workflow_warnings.where(kind: Workflows::ImmutableReviewHeadBarrier::EXHAUSTION_WARNING_KIND).exists?
      end
    end

    class CancelledTail < Base
      declares :cancelled_tail, action: :advance, target: :earliest_cancelled_step, guidance: :none,
        headline: "A cancelled tail has no runnable step",
        explanation: "Resume from the earliest cancelled step so the remaining workflow can continue."

      # A block that cancelled the tail fails the Workflow for whichever
      # check sees it first -- an uncleared retry barrier when the tail holds a
      # loop collector -- but it is the same cancelled tail.
      def self.match?(workflow)
        failure_reason(workflow) == "no_runnable_steps_after_cancellation" ||
          RetryFailedStepEnqueuer.cancelled_by_block_step_for(workflow).present?
      end

      def self.target_step(workflow)
        RetryFailedStepEnqueuer.cancelled_by_block_step_for(workflow) ||
          Workflows::StepPreloader.sorted(workflow.steps.where(state: "cancelled")).first
      end
    end

    class PublicationMissing < Base
      declares :publication_missing, action: :retry_step, target: :publication_step, guidance: :none,
        headline: "Publication is missing after successful work",
        explanation: "Retry only the cancelled publication step using the validated workflow head."

      def self.match?(workflow) = failure_reason(workflow) == "pr_publication_missing_after_success"
    end

    class UnclearedBarrier < Base
      declares :uncleared_barrier, action: :escalate, target: :retry_barrier, guidance: :none,
        headline: "A retry barrier remained after success",
        explanation: "Inspect and clear the unresolved retry barrier before continuing."

      def self.match?(workflow) = failure_reason(workflow) == "uncleared_retry_until_barrier_after_success"
    end

    class TerminalDescendantFailed < Base
      declares :terminal_descendant_failed, action: :retry_step, target: :failed_step, guidance: :none,
        headline: "An earlier workflow step failed",
        explanation: "Retry the failed step before allowing the workflow to finish."

      def self.match?(workflow) = failure_reason(workflow) == "terminal_descendant_failed_after_success"
    end

    REGISTRY = [
      CleanedUp, NotLatest, Blocked, StrandedStep, NoProgress, LandingRepairExhausted,
      LoopExhausted, ReviewBudgetExhausted, CancelledTail, PublicationMissing, UnclearedBarrier,
      TerminalDescendantFailed
    ].freeze

    REASON_SHAPES = {
      GraderLoopProgress::NO_PROGRESS_REASON => NoProgress,
      StepDispatcher::LOOP_EXHAUSTED_AFTER_GRADER_FAILURE => LoopExhausted,
      "no_runnable_steps_after_cancellation" => CancelledTail,
      "pr_publication_missing_after_success" => PublicationMissing,
      "uncleared_retry_until_barrier_after_success" => UnclearedBarrier,
      "terminal_descendant_failed_after_success" => TerminalDescendantFailed
    }.merge(LandingRepairExhausted::VARIANTS.to_h { |reason, _shape| [ reason, LandingRepairExhausted ] }).freeze

    module_function

    def for(workflow)
      resolver = REGISTRY.find { |candidate| candidate.match?(workflow) }
      resolver&.declaration_for(workflow)
    end

    def target_for(workflow)
      resolver = REGISTRY.find { |candidate| candidate.match?(workflow) }
      resolver&.target_step(workflow)
    end

    def for_reason(reason)
      resolver = REASON_SHAPES[reason.to_s]
      return unless resolver

      LandingRepairExhausted::VARIANTS[reason.to_s] || resolver.shape
    end
  end
end
