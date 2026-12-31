module WorkEngine
  # Ordinary queue launches leave no AutoRetryAttempt. Count those failures
  # alongside in-place attempts, across providers, since the last successful
  # Workflow of this definition. A failed Workflow still awaiting its first
  # repair is the input to the decision, not a spent repair.
  class RelaunchCircuit
    OPERATION_BY_KIND = {
      "retry_workflow" => :retry_step, "failed_step" => :retry_step,
      "fresh_session" => :retry_step, "resume_failed_step" => :resume_session,
      "switch_provider_step" => :switch_provider, "deploy_fix" => :deploy_fix,
      "switch_provider" => :switch_provider, "retry_from_source" => :retry_from_source,
      "rerun_graders" => :rerun_graders, "rebuild_train" => :rebuild_train
    }.freeze

    def self.problem(run)
      run&.run_diagnostic&.problem_code.presence ||
        run&.run_failure_classification&.classification.presence ||
        run&.workflow&.problem_code.presence || run&.agent_outcome.presence
    end

    def self.deploy_changed?(run)
      failed = run&.app_revision
      current = SyrusVersion.current
      failed.present? && current.present? && failed != "dev" && current != "dev" && failed != current
    end

    def self.alternate_provider(run)
      failed = run.agent_provider.presence || run.workflow.agent_provider
      ProviderRouting::Resolver.call(job: run.job, task_key: "retry").map(&:provider).find do |provider|
        provider.present? && provider != failed && !App::ProviderAvailability.for_user(run.job.user, provider)&.dig(:open)
      end
    end

    def self.open?(job, definition:)
      open_job_ids([ job.id ], definition:).include?(job.id)
    end

    # Group dispatchers can launch directly without taking the solo queue
    # path. Check every member so a change of train anchor cannot reset it.
    # Explicit rebuilds have separate admission (operator or charged rung).
    def self.train_hold_reason(members, definition:, rebuild:)
      return if rebuild

      held = open_job_ids(members.map(&:id), definition:)
      member = members.find { |job| held.include?(job.id) }
      "#{member.slug} is blocked: landing_repair_exhausted" if member
    end

    # Only the queue listing shares this snapshot. Dispatch always reads again.
    def self.open_job_ids(job_ids, definition:)
      # Filter before MAX so another definition cannot supply the failure
      # or reset the circuit. Bundles and Epic trains share a trigger.
      trigger_kind = WorkDefinitions.for(definition).workflow_trigger_kind
      scope = Workflow.left_joins(:work_unit).where(job_id: job_ids, trigger_kind:, state: %w[failed succeeded])
        .where("COALESCE(work_units.kind, workflows.trigger_kind) = ?", definition)
      latest_ids = scope.group(:job_id).select("MAX(workflows.id)")
      latest = Workflow.where(id: latest_ids, state: "failed").preload(:work_unit).index_by(&:id)
      return Set.new if latest.empty?

      last_runs = Run.joins(:step).where(steps: { workflow_id: latest.keys }, state: "failed")
        .group("steps.workflow_id").select("MAX(runs.id)")
      runs = Run.where(id: last_runs).preload(:run_diagnostic, :run_failure_classification, step: :workflow)
        .index_by { |run| run.step.workflow_id }
      circuits = latest.values.filter_map do |workflow|
        code = problem(runs[workflow.id]) || workflow.problem_code
        new(workflow, code) if code.present?
      end
      histories = histories_for(circuits)
      circuits.filter_map do |c|
        # Ordinary landing launches must observe the same deployment wait.
        waiting = c.code == "syrus_defect" && !deploy_changed?(runs[c.workflow.id])
        c.workflow.job_id if waiting || c.open?(histories.fetch(c.workflow.job_id))
      end.to_set
    end

    attr_reader :workflow, :code

    def initialize(workflow, code)
      @workflow = workflow
      @code = code.to_s
    end

    def open?(position = used)
      # A lost worker can interrupt several independent queue launches.
      # Retain the worker-loss ceiling across those launches. Each terminal
      # repair still has only the step and source rungs for its workspace.
      limit = code == RepairLadder::WORKER_DIED_CODE ? RepairLadder.automatic_limit_for(code) : RepairLadder.scenario(code).automatic_limit
      position >= limit
    end

    def used
      self.class.histories_for([ self ]).fetch(workflow.job_id)
    end

    def definition
      workflow.work_unit&.kind || workflow.work_definition.kind
    end

    # One target per job. Read scalar evidence in batches and retain only the
    # target definition's launches since its most recent success.
    def self.histories_for(circuits)
      targets = circuits.index_by { |c| c.workflow.job_id }
      return {} if targets.empty?

      definition = Arel.sql("COALESCE(work_units.kind, workflows.trigger_kind)")
      scope = Workflow.left_joins(:work_unit).where(job_id: targets.keys)
        .where("COALESCE(work_units.kind, workflows.trigger_kind) IN (?)", circuits.map(&:definition).uniq)
      successes = scope.where(state: "succeeded").group(:job_id, definition).maximum("workflows.id")
      rows = scope.where.not(state: "succeeded").reorder(:id)
        .pluck(:job_id, :id, definition, :state, :problem_code).select do |job_id, id, kind, _, _|
          kind == targets.fetch(job_id).definition && id > successes.fetch([ job_id, kind ], 0)
        end
      ids = rows.map(&:second)
      codes = circuits.map(&:code).uniq
      attempts = AutoRetryAttempt.where(workflow_id: ids, failure_classification: codes,
        skip_disposition: [ nil, AutoRetryAttempt::CHARGED_DISPOSITION ]).reorder(:id)
        .pluck(:workflow_id, :failure_classification, :retry_kind).group_by { |id, code, _| [ id, code ] }
      failure = Arel.sql("COALESCE(run_diagnostics.problem_code, run_failure_classifications.classification, runs.agent_outcome)")
      failures = Run.joins(:step).left_joins(:run_diagnostic, :run_failure_classification)
        .where(steps: { workflow_id: ids }, state: "failed").distinct.pluck("steps.workflow_id", failure).to_set
      by_job = rows.group_by(&:first)
      targets.transform_values do |c|
        positions = by_job.fetch(c.workflow.job_id, []).flat_map do |_, id, _, state, problem|
          charges = attempts[[ id, c.code ]]
          # A preserved launch with recorded attempts is counted only once.
          next charges.map { |_, _, kind| c.position_for(kind) } if charges
          next [] unless state == "failed" && id != c.workflow.id

          problem == c.code || failures.include?([ id, c.code ]) ? [ 0 ] : []
        end
        history_used(positions)
      end
    end

    def position_for(kind)
      index = RepairLadder.scenario(code).operations.index(OPERATION_BY_KIND[kind])
      index ? index + 1 : 0
    end

    def self.history_used(positions)
      positions.reduce(0) { |used, position| [ used + 1, position ].max }
    end
  end
end
