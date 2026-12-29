module WorkEngine
  # Ordinary queue launches leave no AutoRetryAttempt. Count those failures
  # alongside in-place attempts, across providers, since the last successful
  # Workflow of this definition. A failed Workflow still awaiting its first
  # repair is the input to the decision, not a spent repair.
  class RelaunchCircuit
    OPERATION_BY_KIND = {
      "fresh_session" => :retry_step, "resume_failed_step" => :resume_session,
      "switch_provider" => :switch_provider, "retry_from_source" => :retry_from_source,
      "rerun_graders" => :rerun_graders, "rebuild_train" => :rebuild_train
    }.freeze

    def self.problem(run)
      run&.run_diagnostic&.problem_code.presence ||
        run&.run_failure_classification&.classification.presence ||
        run&.workflow&.problem_code.presence || run&.agent_outcome.presence
    end

    def self.alternate_provider(run)
      failed = run.agent_provider.presence || run.workflow.agent_provider
      ProviderRouting::Resolver.call(job: run.job, task_key: "retry").map(&:provider).find do |provider|
        provider.present? && provider != failed && !App::ProviderAvailability.for_user(run.job.user, provider)&.dig(:open)
      end
    end

    def self.open?(job, kinds:)
      latest = job.workflows.where(trigger_kind: kinds, state: %w[failed succeeded])
        .reorder(id: :desc).select(:id, :job_id, :trigger_kind, :state, :problem_code).first
      return false unless latest&.failed?

      run_id = latest.runs.where(state: "failed").reorder(id: :desc).pick(:id)
      run = Run.find_by(id: run_id) if run_id
      code = problem(run) || latest.problem_code
      return false unless code.present?

      new(latest, code).open?
    end

    def initialize(workflow, code)
      @workflow = workflow
      @code = code.to_s
    end

    def open?
      # A lost worker can interrupt several independent queue launches.
      # Retain the worker-loss ceiling across those launches. Each terminal
      # repair still has only the step and source rungs for its workspace.
      limit = code == RepairLadder::WORKER_DIED_CODE ? RepairLadder.automatic_limit_for(code) : RepairLadder.scenario(code).automatic_limit
      used >= limit
    end

    def used
      definition = workflow.work_unit&.kind || workflow.work_definition.kind
      scope = Workflow.left_joins(:work_unit).where(job_id: workflow.job_id)
        .where("COALESCE(work_units.kind, workflows.trigger_kind) = ?", definition)
      success = scope.where(state: "succeeded").maximum("workflows.id")
      scope = scope.where("workflows.id > ?", success) if success
      attempts = AutoRetryAttempt.where(job_id: workflow.job_id, workflow_id: scope.select("workflows.id"),
        failure_classification: code, skip_disposition: [ nil, AutoRetryAttempt::CHARGED_DISPOSITION ])
      previous = scope.where(state: "failed").where.not(id: workflow.id)
      failures = Run.where(job_id: workflow.job_id, state: "failed").left_joins(:run_diagnostic, :run_failure_classification)
        .where("COALESCE(run_diagnostics.problem_code, run_failure_classifications.classification, runs.agent_outcome) = ?", code)
      matching = previous.where(problem_code: code).or(previous.where(id: Step.where(id: failures.select(:step_id)).select(:workflow_id)))
      # A queue replacement of a preserved workflow must not double-count
      # its attempts. Skipping an unavailable session also consumes its slot.
      kinds = attempts.pluck(:retry_kind)
      count = kinds.size + matching.where.not(id: attempts.select(:workflow_id)).count
      operations = RepairLadder.scenario(code).operations
      floor = kinds.filter_map { |kind| operations.index(OPERATION_BY_KIND[kind]) }.max
      floor ? [ count, floor + 1 ].max : count
    end

    private

    attr_reader :workflow, :code
  end
end
