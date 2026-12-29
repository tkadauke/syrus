module Repairs
  # Only the iteration that stopped this workflow may be reopened. The
  # collector still reads every member, including previously successful ones.
  class GraderRerun < Data.define(:snapshot, :collector, :shards)
    def self.for(workflow, target)
      return unless target&.kind.in?(%w[grader grader_collect grader_fanout])
      return unless Feature.distributed_workflow_dag_enabled?(workflow.job.repository)

      iteration = workflow.steps.where(loop_id: target.loop_id, iteration: target.iteration)
      collector = iteration.find_by(kind: "grader_collect")
      return unless collector && (collector.failed? || (collector.cancelled? && collector.runs.none?))
      return if collector.superseded_retry_until_failure? || collector.superseded_by_later_loop_iteration?

      snapshot = WorkflowSourceSnapshots.current_for(workflow)
      return unless snapshot && snapshot.source_ref.start_with?("refs/syrus/")
      head = WorkflowWorkspaceRecovery.latest_mutation_head(workflow)
      return if head.present? && head != snapshot.source_sha

      members = Workflows::StepPreloader.sorted(iteration.where(kind: "grader"))
      return unless members.all? { |step| same_snapshot?(step, snapshot) && step.terminal? }

      failed = members.select(&:failed?)
      outcomes = GraderOutcome.for_failed_steps(failed)
      shards = failed.select { |step| rerunnable?(outcomes.fetch(step.id)) }
      new(snapshot:, collector:, shards:) if shards.any? && shards.first.latest_run
    end

    def self.same_snapshot?(step, snapshot)
      details = step.inline_details
      step.placement_policy == Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT &&
        details["source_snapshot_id"] == snapshot.id &&
        details.fetch("source_snapshot", {}).to_h.all? { |key, value| snapshot[key] == value }
    end

    def self.rerunnable?(outcome)
      outcome.test_failed? || outcome.outcome == GraderOutcome::INFRASTRUCTURE_FAILED ||
        outcome.outcome == GraderOutcome::INCONCLUSIVE
    end

    def identity
      [ snapshot.id, snapshot.source_sha, snapshot.source_ref, collector.id, shards.map(&:id) ]
    end
  end
end
