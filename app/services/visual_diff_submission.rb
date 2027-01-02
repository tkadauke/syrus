class VisualDiffSubmission
  Result = Data.define(:workflow, :run, :error) do
    def success? = error.blank?
  end

  AUTOMATIC_SOURCE = "visual_review".freeze
  MANUAL_SOURCE = "manual".freeze
  BASELINE_TYPE = "visual_diff_baseline_screenshot".freeze
  VISUAL_REVIEW_SOURCE_TRIGGER_KINDS = %w[
    initial retry pr_comment chat_feedback manual_visual_review
  ].freeze

  def self.call(job:, source: MANUAL_SOURCE, after_workflow: nil, after_iteration: nil, reject_invalid_after_artifacts: false)
    new(
      job: job,
      source: source,
      after_workflow: after_workflow,
      after_iteration: after_iteration,
      reject_invalid_after_artifacts: reject_invalid_after_artifacts
    ).call
  end

  def self.enqueue_deferred_for_visual_review(workflow)
    iteration = latest_approved_iteration_with_artifacts(workflow)
    return unless iteration

    call(
      job: workflow.job,
      source: AUTOMATIC_SOURCE,
      after_workflow: workflow,
      after_iteration: iteration["iteration"]
    )
  rescue StandardError => e
    Rails.logger.warn("[VisualDiffSubmission] deferred enqueue failed for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
    nil
  end

  def self.enqueue_deferred_for_job(job)
    return unless job.reload.implemented?

    job.workflows
      .where(trigger_kind: VISUAL_REVIEW_SOURCE_TRIGGER_KINDS)
      .reorder(created_at: :desc, id: :desc)
      .each do |workflow|
        result = enqueue_deferred_for_visual_review(workflow)
        return result if result&.success?
      end
  end

  def self.visual_review_source_workflow?(workflow)
    workflow.present? && workflow.trigger_kind.in?(VISUAL_REVIEW_SOURCE_TRIGGER_KINDS)
  end

  def self.latest_approved_iteration_with_artifacts(workflow)
    Array(workflow.artifact("visual_review_iterations")).reverse.find do |iteration|
      iteration.is_a?(Hash) &&
        iteration["verdict"] == "approved" &&
        Array(iteration["artifacts"]).any?
    end
  end

  attr_reader :job, :source, :after_workflow, :after_iteration, :reject_invalid_after_artifacts

  def initialize(job:, source:, after_workflow:, after_iteration:, reject_invalid_after_artifacts:)
    @job = job
    @source = source.to_s
    @after_workflow = after_workflow
    @after_iteration = after_iteration
    @reject_invalid_after_artifacts = reject_invalid_after_artifacts
  end

  def call
    if source == AUTOMATIC_SOURCE && !job.reload.implemented?
      return failure("Automatic visual comparison is obsolete once the Job leaves implemented state.")
    end

    return failure("Before/after comparison can only be run on implemented, approved, or landing Jobs with no active run.") unless runnable?
    return failure("Visual review is not configured for this repository.") unless ManualVisualReviewSubmission.visual_review_configured?(job)
    return failure("No visual review screenshots are available to compare.") if raw_after_artifacts.empty?
    if reject_invalid_after_artifacts && after_artifact_validation.accepted_artifacts.empty?
      reasons = after_artifact_validation.rejected_artifacts.filter_map { |artifact| artifact["rejected_reason"] }.join(" ")
      return failure("No usable visual review screenshots are available to compare. #{reasons}".strip)
    end

    result = WorkUnits::Launcher.create_and_start!(
      kind: "visual_diff",
      job: job,
      artifacts: launch_artifacts,
      idempotency_key: idempotency_key,
      source_type: "visual_diff",
      source_id: after_workflow&.id,
      completion_aware: source == AUTOMATIC_SOURCE,
      before_start: ->(workflow) { workflow.update!(priority: "low") }
    )
    Result.new(workflow: result.workflow, run: result.run, error: nil)
  end

  def self.visual_review_configured?(job)
    Workflows::CompositionAnchors.judges(job:, trigger_kind: "initial", agent_step: "implement")
      .any? { |loop| loop.steps.last == "visual_review" }
  end

  def self.cancel_obsolete_automatic_work!(jobs)
    Workflow
      .where(job_id: Array(jobs).map(&:id), trigger_kind: "visual_diff", state: Workflow::TriggerKind::ACTIVE_STATES)
      .find_each do |workflow|
        next unless workflow.artifact("visual_diff_source") == AUTOMATIC_SOURCE
        next if workflow.job.implemented?

        WorkUnits::WorkflowCancellation.cancel!(
          workflow,
          reason: "visual_diff_obsolete",
          artifacts: {
            "cancelled_reason" => "visual_diff_obsolete",
            "visual_diff_cancelled_at" => Time.current.iso8601
          }
        )
      end
  end

  def self.comparison_available?(job)
    new(job:, source: MANUAL_SOURCE, after_workflow: nil, after_iteration: nil,
      reject_invalid_after_artifacts: true).comparison_available?
  end

  def comparison_available? = after_artifact_validation.accepted_artifacts.any?

  private

  def failure(message)
    Result.new(workflow: nil, run: nil, error: message)
  end

  def runnable?
    job.visual_diff_runnable?
  end

  def idempotency_key
    return nil if source == MANUAL_SOURCE

    "visual-diff:#{job.id}:#{after_workflow&.id}:#{after_iteration}"
  end

  def launch_artifacts
    validation = after_artifact_validation
    {
      "visual_diff_source" => source,
      "visual_diff_after_workflow_id" => after_workflow&.id,
      "visual_diff_after_iteration" => after_iteration,
      "visual_diff_after_artifacts" => validation.accepted_artifacts,
      "visual_diff_rejected_after_artifacts" => validation.rejected_artifacts,
      "visual_diff_baseline_type" => BASELINE_TYPE
    }
  end

  def after_artifacts
    @after_artifacts ||= after_artifact_validation.accepted_artifacts
  end

  def after_artifact_validation
    @after_artifact_validation ||= VisualReviewEvidenceGuard.validate_visual_diff_after_artifacts(
      job: job,
      artifacts: raw_after_artifacts
    )
  end

  def raw_after_artifacts
    @raw_after_artifacts ||= begin
      if after_workflow
        artifacts_for_workflow(after_workflow, after_iteration)
      else
        latest_visual_artifacts
      end
    end
  end

  def latest_visual_artifacts
    job.workflows
      .where(trigger_kind: VISUAL_REVIEW_SOURCE_TRIGGER_KINDS)
      .reorder(created_at: :desc, id: :desc)
      .lazy
      .map { |workflow| artifacts_for_workflow(workflow, nil) }
      .find(&:present?) || []
  end

  def artifacts_for_workflow(workflow, iteration_number)
    iterations = Array(workflow.artifact("visual_review_iterations"))
    iterations = iterations.select { |entry| entry["iteration"].to_i == iteration_number.to_i } if iteration_number.present?
    iterations.reverse_each.flat_map { |entry| Array(entry["artifacts"]) }.select { |entry| entry.is_a?(Hash) && entry["image_url"].present? }
  end
end
