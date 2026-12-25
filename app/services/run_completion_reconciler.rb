class RunCompletionReconciler
  Result = Data.define(:reconciled, :reason) do
    def reconciled? = reconciled
  end

  PR_OPENED_PATTERN = /pr_open: opened PR #(?<number>\d+)/.freeze
  UPSTREAM_PR_OPENED_PATTERN = /pr_open: opened upstream PR \S+#(?<number>\d+)/.freeze
  FORK_REVIEW_PR_OPENED_PATTERN = /pr_open: opened fork review PR #(?<number>\d+)/.freeze
  EXISTING_PR_PUSHED_PATTERN = /pr_open: branch pushed for existing PR #(?<number>\d+)/.freeze
  EXISTING_FORK_REVIEW_PR_PUSHED_PATTERN =
    /pr_open: branch pushed for existing fork review PR #(?<number>\d+)/.freeze
  PR_OPEN_RECOVERY_LOG_LIMIT = 200
  TERMINAL_RECOVERY_STEP_KINDS = %w[
    auto_merge
    external_pr_merge
    merge_train_land
    merge_train_land_after_rebase
    pr_open
  ].freeze

  def self.call(...) = new(...).call

  def self.terminal_recovery_step_kind?(kind)
    TERMINAL_RECOVERY_STEP_KINDS.include?(kind.to_s)
  end

  def initialize(run, allow_terminal_recovery: false)
    @run = run
    @step = run.step
    @workflow = @step&.workflow
    @job = run.job
    @allow_terminal_recovery = allow_terminal_recovery
  end

  def call
    return unreconciled unless terminal_recovery_allowed?
    return unreconciled unless recoverable_state?(run, :run)
    return unreconciled unless recoverable_state?(step, :step)
    return unreconciled unless recoverable_state?(workflow, :workflow)

    strategy = Step::Kind.fetch(step.kind).reconcile_strategy
    return reconcile_successful_handler_return if strategy.blank? && successful_handler_terminal_recovery?
    return unreconciled unless strategy

    send(:"reconcile_#{strategy}")
  rescue ArgumentError
    unreconciled
  end

  private

  attr_reader :run, :step, :workflow, :job

  def terminal_recovery_allowed?
    return true unless allow_terminal_recovery
    return true if TERMINAL_RECOVERY_STEP_KINDS.include?(step.kind)
    return true if successful_handler_terminal_recovery_step?

    @unreconciled_reason = "#{step.kind} is not eligible for terminal recovery"
    false
  end

  def successful_handler_terminal_recovery?
    allow_terminal_recovery && successful_handler_terminal_recovery_step?
  end

  def successful_handler_terminal_recovery_step?
    return false if grader_result_already_collected?

    Step::Kind.fetch(step.kind).deterministic_idempotent_repair?
  rescue ArgumentError
    false
  end

  def grader_result_already_collected?
    return false unless step&.kind == "grader"

    workflow.steps
            .where(kind: "grader_collect", loop_id: step.loop_id, iteration: step.iteration)
            .where.not(started_at: nil)
            .exists?
  end

  def reconcile_successful_handler_return
    return unreconciled unless workflow.running? || workflow.failed?

    reason = "#{step.kind}: handler returned successfully after terminal race"
    reopen_failed_workflow_for_terminal_race!(reason) if workflow.failed?
    revive_terminal_cleanup_descendants!(reason)
    force_step_success_after_terminal_race!(reason)

    Result.new(reconciled: true, reason: reason)
  end

  def recoverable_state?(record, label)
    return true if record&.running?
    return false unless allow_terminal_recovery
    return false unless record
    return true if deterministic_success_step_recovered_state?(record, label)

    if record.cancelled? || record.failed?
      true
    elsif record.terminal?
      @unreconciled_reason = "#{label} is #{record.state}, not running, failed, or cancelled"
      false
    else
      @unreconciled_reason = "#{label} is #{record.state}, not running"
      false
    end
  end

  def deterministic_success_step_recovered_state?(record, label)
    label == :step &&
      successful_handler_terminal_recovery_step? &&
      (record.queued? || record.succeeded?)
  end

  def reconcile_pr_open
    event = pr_open_completion_event
    return unreconciled unless event

    pr_number = event.fetch(:number)
    number_attribute = event.fetch(:number_attribute)
    if job.public_send(number_attribute).blank?
      job.update!(
        number_attribute => pr_number,
        branch_name: job.branch_name.presence || WorkflowWorkspace.new(workflow).branch_name
      )
    end

    return unreconciled unless job.reload.public_send(number_attribute).to_i == pr_number

    if terminal_recovery_required?
      recover_success!(event.fetch(:reason))
    else
      mark_run_succeeded!
      sync_step_from_run!

      # after_commit normally advances the workflow. Keep an explicit
      # backstop for reaper paths and tests where the callback may be delayed.
      StepDispatcher.advance_from(step.reload) if workflow.reload.running?
      finish_workflow_if_terminal!
    end

    Result.new(reconciled: true, reason: event.fetch(:reason))
  end

  def pr_open_completion_event
    run.job_logs.reorder(sequence: :desc).limit(PR_OPEN_RECOVERY_LOG_LIMIT).pluck(:chunk).each do |chunk|
      text = chunk.to_s

      if (match = text.match(PR_OPENED_PATTERN))
        return {
          number: match[:number].to_i,
          number_attribute: :pr_number,
          reason: "pr_open already opened PR ##{match[:number]}"
        }
      end

      if (match = text.match(UPSTREAM_PR_OPENED_PATTERN))
        return {
          number: match[:number].to_i,
          number_attribute: :pr_number,
          reason: "pr_open already opened upstream PR ##{match[:number]}"
        }
      end

      if (match = text.match(FORK_REVIEW_PR_OPENED_PATTERN))
        return {
          number: match[:number].to_i,
          number_attribute: :fork_review_pr_number,
          reason: "pr_open already opened fork review PR ##{match[:number]}"
        }
      end

      if (match = text.match(EXISTING_PR_PUSHED_PATTERN))
        return {
          number: match[:number].to_i,
          number_attribute: :pr_number,
          reason: "pr_open already pushed existing PR ##{match[:number]}"
        }
      end

      if (match = text.match(EXISTING_FORK_REVIEW_PR_PUSHED_PATTERN))
        return {
          number: match[:number].to_i,
          number_attribute: :fork_review_pr_number,
          reason: "pr_open already pushed existing fork review PR ##{match[:number]}"
        }
      end
    end

    nil
  end

  def reconcile_auto_merge
    pr_number = job.pr_number
    return unreconciled unless pr_number.present?

    if job.closed? && job.closure_reason == "pr_merged"
      recover_success!("auto_merge: PR ##{pr_number} already closed as merged by Syrus")
      return Result.new(reconciled: true, reason: "auto_merge: PR ##{pr_number} already closed as merged by Syrus")
    end

    client = GithubClient.for(repository: job.repository, user: job.user)
    pr = client.pull_request(job.repository.slug, pr_number, bypass_cache: true)
    return unreconciled unless pr[:merged]

    recover_success!("auto_merge: PR ##{pr_number} already merged on GitHub")

    Result.new(reconciled: true, reason: "auto_merge: PR ##{pr_number} already merged on GitHub")
  rescue Octokit::NotFound, Octokit::Error => e
    Result.new(reconciled: false, reason: "auto_merge: GitHub check failed: #{e.message}")
  end

  def reconcile_external_pr_merge
    pr_number = job.external_pr_number
    return unreconciled unless pr_number.present?

    if job.closed? && job.closure_reason == "external_pr_merged"
      recover_success!("external_pr_merge: external PR ##{pr_number} already closed as merged by Syrus")
      return Result.new(reconciled: true, reason: "external_pr_merge: external PR ##{pr_number} already closed as merged by Syrus")
    end

    client = GithubClient.for(repository: job.repository, user: job.user)
    pr = client.pull_request(job.repository.slug, pr_number, bypass_cache: true)
    return unreconciled unless pr[:merged]

    recover_success!("external_pr_merge: external PR ##{pr_number} already merged on GitHub")

    Result.new(reconciled: true, reason: "external_pr_merge: external PR ##{pr_number} already merged on GitHub")
  rescue Octokit::NotFound, Octokit::Error => e
    Result.new(reconciled: false, reason: "external_pr_merge: GitHub check failed: #{e.message}")
  end

  def reconcile_merge_train_land
    pr_number = workflow.artifact(Steps::MergeTrainLand::INTEGRATION_PR_ARTIFACT).to_s.presence
    return unreconciled unless pr_number.present?

    client = GithubClient.for(repository: job.repository, user: job.user)
    pr = client.pull_request(job.repository.slug, pr_number.to_i, bypass_cache: true)
    return unreconciled unless pr[:merged]

    recover_success!("merge_train_land: integration PR ##{pr_number} already merged on GitHub")

    Result.new(reconciled: true, reason: "merge_train_land: integration PR ##{pr_number} already merged on GitHub")
  rescue Octokit::NotFound, Octokit::Error => e
    Result.new(reconciled: false, reason: "merge_train_land: GitHub check failed: #{e.message}")
  end

  def unreconciled
    Result.new(reconciled: false, reason: @unreconciled_reason)
  end

  def recover_success!(reason)
    if allow_terminal_recovery
      force_success_after_terminal_race!(reason)
    else
      mark_run_succeeded!
      sync_step_from_run!

      StepDispatcher.advance_from(step.reload) if workflow.reload.running?
      finish_workflow_if_terminal!
    end
  end

  def mark_run_succeeded!
    if run.may_succeed?
      run.succeed!
      run.save!
    elsif run.succeeded?
      true
    else
      raise "Run cannot transition to succeeded from #{run.state}"
    end
  end

  def sync_step_from_run!
    sync = Steps::StateSynchronizer.from_latest_terminal_run!(step, runs: step.runs.to_a)
    raise sync.reason unless sync.synchronized?
  end

  def finish_workflow_if_terminal!
    workflow.reload
    return unless workflow.running?
    return if workflow.active_descendants?
    if workflow.uncleared_retry_until_barrier?
      workflow.failure_reason = "uncleared_retry_until_barrier_after_success"
      workflow.declare_problem_for_reason(workflow.failure_reason, evidence: { source: "run_completion_reconciler" })
      workflow.artifacts = workflow.artifacts.to_h.merge("failure_reason" => workflow.failure_reason)
      workflow.fail!
      workflow.save!
      return
    end
    return unless workflow.may_succeed?

    workflow.succeed!
    workflow.save!
  end

  def terminal_recovery_required?
    allow_terminal_recovery && [ run, step, workflow ].any? { |record| record&.terminal? && !record.succeeded? }
  end

  def force_step_success_after_terminal_race!(reason)
    now = Time.current
    was_cancelled = step.cancelled?
    StateTransition.with_source("reconciler", reason: "post_handler_terminal_success_race", metadata: { reason: reason }) do
      force_state!(run, "succeeded", now)
      force_state!(step, "succeeded", now)
    end
    strip_stale_cancellation_details!(step) if was_cancelled
    Runs::LifecyclePropagation.succeeded!(run.reload)
    Runs::LifecyclePropagation.terminal!(run)

    StepDispatcher.advance_from(step.reload) if workflow.reload.running?
    finish_workflow_if_terminal!
  end

  def revive_terminal_cleanup_descendants!(reason)
    cursor = step.next_step
    while cursor
      if terminal_cleanup_cancelled_without_run?(cursor)
        revive_terminal_cleanup_step!(cursor, reason)
      end
      cursor = cursor.next_step
    end
  end

  def terminal_cleanup_cancelled_without_run?(candidate)
    candidate.cancelled? &&
      !candidate.superseded_retry_until_failure? &&
      candidate.runs.none? &&
      candidate.terminal_workflow_cleanup_cancelled?
  end

  def revive_terminal_cleanup_step!(candidate, reason)
    details = candidate.details.to_h.except(*Step::CANCELLATION_DETAIL_KEYS)
    now = Time.current

    StateTransition.with_source("reconciler", reason: "revive_terminal_cleanup_descendant", metadata: { reason: reason }) do
      from = candidate.state
      candidate.update_columns(
        state: "queued",
        cancellation_reason: nil,
        details: details,
        started_at: nil,
        finished_at: nil,
        updated_at: now
      )
      StateTransition.create!(
        subject: candidate,
        from_state: from,
        to_state: "queued",
        event_name: "reconcile_reopen",
        source: StateTransition.current_source,
        user_id: StateTransition.current_user&.id,
        run_id: StateTransition.current_run_id,
        metadata: StateTransition.current_reason_metadata.merge("reason_key" => StateTransition.current_reason_key).compact
      )
    end
  end

  def reopen_failed_workflow_for_terminal_race!(reason)
    workflow.artifacts = workflow.artifacts.to_h.merge(
      "terminal_success_race_recovered_at" => Time.current.iso8601,
      "terminal_success_race_recovered_step_id" => step.id,
      "terminal_success_race_recovered_run_id" => run.id,
      "terminal_success_race_recovered_reason" => reason
    )
    workflow.failure_reason = nil if workflow.respond_to?(:failure_reason=)
    workflow.reopen!
    workflow.save!
  end

  def force_success_after_terminal_race!(reason)
    now = Time.current
    was_cancelled = step.cancelled?
    StateTransition.with_source("reconciler", reason: "post_handler_terminal_success_race", metadata: { reason: reason }) do
      force_state!(run, "succeeded", now)
      force_state!(step, "succeeded", now)
      force_state!(workflow, "succeeded", now)
    end
    strip_stale_cancellation_details!(step) if was_cancelled
    Runs::LifecyclePropagation.succeeded!(run.reload)
    Runs::LifecyclePropagation.terminal!(run)
    Workflows::LifecyclePropagation.succeeded!(workflow.reload)
  end

  def strip_stale_cancellation_details!(record)
    cleaned = record.details.to_h.except(*Step::CANCELLATION_DETAIL_KEYS)
    return if cleaned == record.details.to_h && record.cancellation_reason.nil?

    record.update_details_columns!(cleaned, cancellation_reason: nil)
  end

  def force_state!(record, state, now)
    from = record.state
    return if from == state

    record.update_columns(state: state, finished_at: now, updated_at: now)
    StateTransition.create!(
      subject: record,
      from_state: from,
      to_state: state,
      event_name: "reconcile_success",
      source: StateTransition.current_source,
      user_id: StateTransition.current_user&.id,
      run_id: StateTransition.current_run_id,
      metadata: StateTransition.current_reason_metadata.merge("reason_key" => StateTransition.current_reason_key).compact
    )
    record.reload
  end

  attr_reader :allow_terminal_recovery
end
