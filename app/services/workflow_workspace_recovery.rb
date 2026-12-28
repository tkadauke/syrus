class WorkflowWorkspaceRecovery
  class_attribute :simulation_runner, instance_accessor: false, default: nil

  Result = Data.define(:status, :workflow, :run, :message) do
    def recovered? = status == "recovered"
    def retry_required? = status == "retry_required"
  end

  Candidate = Data.define(:ref, :sha, :published_at, :id, :source)

  class State
    def self.for(name)
      {
        inspect: Inspect,
        reconstruct: Reconstruct,
        resume: Resume,
        retry_required: RetryRequired
      }.fetch(name)
    end

    def initialize(machine) = @machine = machine
    private attr_reader :machine
  end

  class Inspect < State
    def call
      candidate = machine.durable_candidates.max_by { |entry| [ entry.published_at, entry.id ] }
      return machine.transition(:retry_required, "no durable source snapshot, branch head, or agent checkpoint is available") unless candidate

      machine.candidate = candidate
      machine.transition(:reconstruct)
    end
  end

  class Reconstruct < State
    def call
      machine.workspace.reconstruct_from!(machine.candidate.ref)
      actual = machine.git.run("rev-parse", "HEAD", chdir: machine.workspace.path.to_s).strip
      return machine.transition(:retry_required, "reconstructed HEAD #{actual} did not match durable #{machine.candidate.sha}") unless actual == machine.candidate.sha

      WorkflowWorkspaceLifecycle.record_identity!(
        machine.workflow,
        hostname: SyrusVersion.hostname,
        storage_key: WorkerStorageIdentity.queue_key,
        actor: "workspace_recovery"
      )
      machine.transition(:resume)
    rescue StandardError => e
      machine.transition(:retry_required, "#{e.class}: #{e.message}")
    end
  end

  class Resume < State
    def call
      unsafe_run = machine.active_runs.detect do |run|
        run.running? && !WorkflowWorkspaceRecovery.replay_safe?(run)
      end
      if unsafe_run
        return machine.retry_required("active #{unsafe_run.step.kind} Run may mutate state and cannot be replayed safely")
      end

      replayable = machine.active_runs.reject { |run| machine.live_execution?(run) }
      grader_runs = replayable.select { |run| run.step.kind.in?(PARALLEL_GRADER_KINDS) }
      grader_runs.each { |run| machine.requeue!(run, to_reconstructed_workspace: true) }

      # Every stranded Run goes back to the reconstructed workspace: a review
      # panel queues several non-grader Runs at once, and resuming only the
      # last left the others on the lost worker's resume queue. A running
      # Run here is replay-safe (checked above) and a queued one never ran.
      control_runs = replayable.reject { |run| run.step.kind.in?(PARALLEL_GRADER_KINDS) }
      control_runs.each { |run| machine.requeue!(run, to_reconstructed_workspace: true) }
      control_run = control_runs.last

      resumed = grader_runs + control_runs
      return machine.success(nil, "workspace reconstructed; no active Run needed reconciliation") if resumed.empty?

      machine.success(control_run || grader_runs.last,
        "workspace reconstructed and #{resumed.size} stranded Run#{'s' unless resumed.one?} resumed")
    end
  end

  class RetryRequired < State
    def call
      return machine.release_unused_workspace! if machine.no_live_run_uses_workspace?

      machine.failure
    end
  end

  # Steps placed outside the mutable workflow workspace never read it:
  # immutable-checkout graders run from a recorded source snapshot, and
  # control-plane/external steps run nowhere near it.
  WORKSPACE_FREE_PLACEMENTS = [
    Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
    Step::PlacementPolicy::CONTROL_PLANE,
    Step::PlacementPolicy::EXTERNAL_CONTEXT
  ].freeze

  # Graders and their collectors only judge a tree; they never write the
  # workflow workspace, so a stranded one is safe to replay. The preflight
  # kinds are the same work for a main-branch repair: leaving them out made
  # every main repair that lost its worker mid-preflight fail the whole
  # attempt instead of reconstructing and resuming.
  PARALLEL_GRADER_KINDS = %w[grader preflight_grader].freeze
  REPLAY_SAFE_KINDS = (PARALLEL_GRADER_KINDS + %w[grader_collect preflight_grader_collect]).freeze

  def self.holder_gone?(workflow)
    key = workflow.worker_storage_key.presence || workflow.worker_hostname.presence
    key.present? && !InstanceVersion.worker_queue_live?(Workflow.resume_queue_name(key))
  end

  def self.replay_safe?(run)
    step = run.step
    step.kind.in?(REPLAY_SAFE_KINDS) || WORKSPACE_FREE_PLACEMENTS.include?(step.placement_policy)
  end

  attr_reader :workflow, :workspace, :git, :candidate
  attr_writer :candidate

  def self.call(...)
    return simulation_runner.call(...) if simulation_runner

    new(...).call
  end

  def initialize(workflow:, workspace: nil, git: nil)
    @workflow = workflow
    @git = git || GitRunner.new(workflow: workflow)
    @workspace = workspace || WorkflowWorkspace.new(workflow, git: @git)
  end

  def call
    @state = :inspect
    loop do
      result = State.for(@state).new(self).call
      return result if result.is_a?(Result)
    end
  end

  def transition(state, message = nil)
    @state = state
    @failure_message = message if message
    nil
  end

  def success(run, message)
    Result.new(status: "recovered", workflow: workflow, run: run, message: message)
  end

  def retry_required(message)
    @failure_message = message
    failure
  end

  def failure
    Result.new(status: "retry_required", workflow: workflow, run: active_run, message: @failure_message)
  end

  def active_run
    active_runs.last
  end

  def active_runs
    @active_runs ||= workflow.runs.active.includes(:step).order(:created_at, :id).to_a
  end

  # A missing workspace on the inspected worker says nothing about a Run
  # executing elsewhere: distributed graders run in their own immutable
  # checkout on whichever worker claimed them. A Run whose heartbeat is still
  # advancing has a live process, so replaying it starts a second execution
  # in the same step directory -- which rebuilt a grader's checkout under its
  # running test suite during a rolling deploy.
  LIVE_EXECUTION_HEARTBEAT_WINDOW = 5.minutes

  def live_execution?(run)
    run.running? && run.last_heartbeat_at.present? &&
      run.last_heartbeat_at > LIVE_EXECUTION_HEARTBEAT_WINDOW.ago
  end

  # Compare-and-set on the Run's row: the Runs were read before any of this
  # ran, and one that finished meanwhile must not be reset to queued and
  # executed again.
  #
  # A Run resumed into the workspace just reconstructed here must follow the
  # identity Reconstruct recorded, not be offered to the whole pool: a worker
  # without the workspace cloned it fresh from the Job's branch -- without the
  # checkpoint, so without the implementation's earlier commits -- and a
  # security review resumed that way failed to freeze its evidence three
  # times. Only a Run whose workspace was released, not rebuilt, has no
  # worker to go back to.
  def requeue!(run, to_reconstructed_workspace: false)
    if run.running?
      now = Time.current
      reset = { state: "queued", started_at: nil, finished_at: nil, updated_at: now }
      return false unless Run.where(id: run.id, state: "running").update_all(reset) == 1

      reset.each { |name, value| run[name] = value }
      run.clear_attribute_changes(reset.keys)
      Step.where(id: run.step_id, state: "running").update_all(reset)
      run.step&.reload
    end
    retire_pending_queue_jobs!(run)
    run.workflow.reload if to_reconstructed_workspace
    run.reenqueue!(ignore_workflow_affinity: !to_reconstructed_workspace)
  end

  # A worker that died mid-preflight took the mutable workspace with it, but
  # every live Run was a snapshot grader. Failing the attempt there cancelled
  # every queued grader for nothing: with no live Run that uses the workspace,
  # release the lost worker's hold and resume the stranded Runs elsewhere. A
  # workspace-bound Step that starts later is judged again then.
  def no_live_run_uses_workspace?
    active_runs.any? && active_runs.all? { |run| run.step&.placement_policy.in?(WORKSPACE_FREE_PLACEMENTS) }
  end

  def release_unused_workspace!
    WorkflowWorkspaceLifecycle.clear_routing_affinity!(
      workflow,
      actor: "workspace_recovery",
      reason: "workspace not reconstructable (#{@failure_message}); no live Run uses it"
    )
    stranded = active_runs.reject { |run| live_execution?(run) }
    stranded.each { |run| requeue!(run) }
    success(stranded.last,
      "workspace could not be reconstructed, but no live Run uses the workflow workspace; " \
      "released it and resumed #{stranded.size} stranded Run#{'s' unless stranded.one?}")
  end

  def retire_pending_queue_jobs!(run)
    SolidQueueRunJobPruner.delete_pending_for_run!(run.id)
  end

  def durable_candidates(include_branches: true)
    candidates = []
    WorkflowSourceSnapshots.current_for(workflow)&.then do |snapshot|
      candidates << Candidate.new(ref: snapshot.source_ref, sha: snapshot.source_sha,
        published_at: snapshot.published_at, id: snapshot.id, source: "source_snapshot") if durable_head?(snapshot.source_ref, snapshot.source_sha)
    end
    RunCheckpoint.published.where(workflow_id: workflow.id).recent.each do |checkpoint|
      next unless durable_head?(checkpoint.remote_ref, checkpoint.commit_sha)

      candidates << Candidate.new(ref: checkpoint.remote_ref, sha: checkpoint.commit_sha,
        published_at: checkpoint.published_at, id: checkpoint.id, source: "run_checkpoint")
    end
    return candidates unless include_branches

    branch = workflow.job.branch_name.presence
    if branch && (sha = remote_sha("refs/heads/#{branch}")) && preserves_latest_mutation?(sha)
      candidates << Candidate.new(ref: "refs/heads/#{branch}", sha: sha,
        published_at: workflow.created_at, id: 0, source: "durable_branch")
    end
    candidates.concat(base_branch_candidates)
    candidates
  end

  # A failed attempt can only resume from recorded evidence. A moving base
  # or an unrecorded branch tip cannot establish what the failed Step saw.
  def retry_point
    point = if mutated?
      mutation_recovery_point
    else
      durable_candidates(include_branches: false)
        .max_by { |entry| [ entry.published_at, entry.id ] }
    end
    point || recorded_pr_head
  end

  # True once any of the Workflow's mutation Runs succeeded with a head.
  def mutated? = latest_mutation_head.present?

  # The newest durable ref holding exactly the Workflow's latest successful
  # mutation, for a checkout rebuilt outside this state machine
  # (WorkflowWorkspace#setup on a worker that never had the workspace). nil
  # before any mutation, and never the base branch: once a mutation
  # succeeded, the base is categorically the wrong answer.
  def mutation_recovery_point
    return nil unless mutated?

    durable_candidates.reject { |candidate| candidate.source == "base_branch" }
      .max_by { |candidate| [ candidate.published_at, candidate.id ] }
  end

  private

  def recorded_pr_head
    job = workflow.job
    sha = job.mergeability_head_sha.presence || job.pr_checks_sha.presence
    return unless job.pr_number && sha && preserves_latest_mutation?(sha)

    ref = "refs/pull/#{job.pr_number}/head"
    return unless remote_sha(ref) == sha

    Candidate.new(ref:, sha:, published_at: workflow.created_at, id: job.pr_number, source: "pr_head")
  end

  # Between a successful prepare and the first mutation, a workflow has no
  # source snapshot, no published checkpoint, and no branch of its own. That is
  # the normal state of a freshly prepared Job, not a corrupt one -- and
  # without a candidate here the ordinary event of "the worker holding a
  # just-prepared workspace was replaced" has no recovery point at all, so the
  # workflow is failed instead of simply re-prepared.
  #
  # The base branch is the same ref prepare checked out, and with no mutation
  # recorded there is nothing of the agent's to lose by going back to it. The
  # guard is `latest_mutation_head` being blank, not merely
  # `preserves_latest_mutation?`: once any mutation has succeeded, the base
  # branch is categorically the wrong answer, because reconstructing from it
  # would silently grade or publish a checkout without the implementation.
  #
  # `id: -1` keeps it the lowest-priority candidate, so a tie with the Job's
  # own branch at the same timestamp resolves to the more specific ref.
  def base_branch_candidates
    return [] if latest_mutation_head.present?

    base = workflow.job.effective_base_branch.presence
    return [] unless base

    ref = "refs/heads/#{base}"
    sha = remote_sha(ref)
    return [] unless sha

    [ Candidate.new(ref: ref, sha: sha, published_at: workflow.created_at, id: -1, source: "base_branch") ]
  end

  def durable_head?(ref, sha)
    preserves_latest_mutation?(sha) && remote_sha(ref) == sha
  end

  # A snapshot or checkpoint from before the latest successful mutation is a
  # valid Git object but not a valid recovery point. Choosing it would silently
  # grade or publish a checkout without the implementation. Be conservative:
  # when the exact mutation head was not published, fail into the fresh
  # workflow retry path instead of attempting to replay mutable work.
  def preserves_latest_mutation?(sha)
    latest_mutation_head.blank? || sha == latest_mutation_head
  end

  def latest_mutation_head
    return @latest_mutation_head if defined?(@latest_mutation_head)

    @latest_mutation_head = self.class.latest_mutation_head(workflow)
  end

  # The head of the Workflow's newest successful mutation Run. (A class
  # method, so `private` above does not apply.)
  #
  # `Workflow#runs` is already ordered by `created_at` ascending, so an
  # `order` here only appended a tie-breaker and the answer was the *oldest*
  # mutation. A stacked child's repaired head (stack_base_agent_rebase, after a
  # second implement round) was then passed over for the first implement's
  # checkpoint: the trailing pr_open rebuilt on a fresh worker from work that
  # predated the replay, replayed it onto the parent again, and conflicted.
  def self.latest_mutation_head(workflow)
    workflow.runs.joins(:step)
      .where(steps: { kind: RunCheckpointPublisher::MUTATION_STEP_KINDS }, state: "succeeded")
      .where.not(head_sha: [ nil, "" ])
      .reorder(Arel.sql("COALESCE(runs.finished_at, runs.created_at) DESC, runs.id DESC"))
      .pick(:head_sha)
  end

  # A best-effort probe: the answer is this ref's remote sha, or nothing.
  #
  # Every caller treats nil as "not a usable recovery point", so any failure to
  # ask is that same answer -- and failing to ask has more causes than a git
  # error. Authenticating the request raises ArgumentError when the Job's user
  # has no usable GitHub token, which escaped this rescue and took the whole
  # repair down with it, turning "I could not reach the remote" into a crashed
  # reconciler pass. Logged rather than silent, because a token that never
  # works is worth seeing in the log even though it is not worth failing on.
  def remote_sha(ref)
    output = GithubAuthenticatedGit.run(
      repository: workflow.job.repository, user: workflow.job.user, git: git,
      operation_type: "git_workspace_recovery_ls_remote"
    ) { |url| git.run("ls-remote", url, ref, chdir: Dir.tmpdir, env: { "GIT_TERMINAL_PROMPT" => "0" }) }
    GitRunner.remote_ref_sha(output, ref)
  rescue StandardError => e
    Rails.logger.info(
      "[WorkflowWorkspaceRecovery] could not resolve #{ref} for Workflow ##{workflow.id}: #{e.class}: #{e.message}"
    )
    nil
  end
end
