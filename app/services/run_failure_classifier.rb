class RunFailureClassifier
  # The adapter from raw exceptions and log evidence into the shared failure
  # vocabulary (Problem::Kind). `classification` is the string this classifier
  # has always emitted and every consumer still reads; `#problem` is the same
  # value resolved through the registry, which is what lets a Try branch, a
  # reconciler issue and this classification be checked against each other.
  #
  # `provenance` is how the classification was found (Problem::PROVENANCES):
  # the provenance the failing step's declared Problem carried, or `inferred`
  # for every branch that worked the code out from the run's own evidence.
  #
  # `problem_evidence` is the declared Problem's evidence, copied onto the
  # classification row so the verdict survives RunDiagnostic retention.
  Result = Data.define(:classification, :confidence, :retryable, :reason, :diagnostic_summary, :classifier_inputs, :provenance, :problem_evidence) do
    def initialize(provenance: "inferred", problem_evidence: nil, **members)
      super(provenance: provenance.to_s, problem_evidence: problem_evidence, **members)
    end

    def problem(evidence: nil)
      Problem.resolve(classification, evidence: evidence || problem_evidence || {}, provenance: provenance)
    end
  end

  RECENT_LOG_LIMIT = 25
  # How far either side of a run's death to look for a rollout. Wide enough to
  # cover a drain that starts before the run dies and a node still churning
  # after died 5.5 minutes after the last new pod came up.
  DEPLOY_ROLLOVER_WINDOW = 10.minutes
  OCTOKIT_TRANSIENT_ERROR_CLASS = /\AOctokit::(?:ServiceUnavailable|BadGateway|InternalServerError|TooManyRequests)\z/

  def self.classify(run)
    new(run).classify
  end

  # The verdict for a run this classifier could not read: no declared problem,
  # no recognisable exception, no matching log evidence. Named because
  # `persist!` has to be able to tell "I could not classify this" apart from
  # every real answer.
  UNCLASSIFIED = "application_error".freeze
  UNCLASSIFIED_CONFIDENCE = 0.40

  # Precedence, highest first: a verdict a repair wrote, a Problem the step
  # declared, then inference from text. The last two are ordered inside
  # #classify; the first is kept here, because only the record knows who
  # wrote it.
  def self.persist!(run, result: nil)
    record = run.run_failure_classification || run.build_run_failure_classification
    return record if record.persisted? && record.written_by_repair?

    result ||= classify(run)
    return record if record.persisted? && superseded_by_unclassified?(record, result)
    return record if record.persisted? && declared_survives_pruned_diagnostic?(record, result, run)

    record.assign_attributes(
      classification: result.classification,
      confidence: result.confidence,
      retryable: result.retryable,
      reason: result.reason,
      diagnostic_summary: result.diagnostic_summary,
      classifier_inputs: result.classifier_inputs,
      provenance: result.provenance,
      problem_evidence: result.problem_evidence,
      classified_at: Time.current
    )
    record.save!
    record
  end

  # A declared code (structured, or a registered source adapter's) is a fact
  # the failing site decided; a re-derivation is only a guess. Once the
  # diagnostic that carried the declaration is pruned, every branch of #classify
  # can only infer, and an inferred answer must not replace the declared one
  # (formal/SyrusModel/FailureEvidence.lean, declared_never_downgraded). While
  # the diagnostic still exists, a re-derivation that declares again still wins.
  def self.declared_survives_pruned_diagnostic?(record, result, run)
    record.declared? && result.provenance == "inferred" && run.run_diagnostic.nil?
  end

  # Writing "I could not classify this" over a definite answer loses
  # information, and callers act on the difference. A run the work engine
  # failed deliberately -- a workspace it could not reconstruct, say -- carries
  # no exception and no agent output, because the repair is what ended it. Every
  # branch below therefore misses, the fallback wins, and a confident retryable
  # verdict became `application_error, retryable: false` the next time anything
  # re-classified. AutoRetryJob re-classifies before acting, so that silently
  # cancelled the retry the repair had just scheduled and left the Job failed
  # with no second attempt.
  #
  # A re-derivation that *did* find something still wins, however it compares:
  # new evidence is the reason to re-classify at all. Only the no-evidence
  # fallback defers, and only to a verdict that was more confident than a guess.
  def self.superseded_by_unclassified?(record, result)
    return false unless result.classification == UNCLASSIFIED
    return false unless result.confidence <= UNCLASSIFIED_CONFIDENCE

    record.confidence.to_f > result.confidence
  end

  def initialize(run)
    @run = run
  end

  def classify
    # A step that knew what went wrong already said so. Reading that first is
    # the difference between a fact and a guess: every branch below infers a
    # meaning from log text, and the merge-train branches in particular used
    # to regex-match Syrus's own messages back into a code the step had
    # already computed --- and missed most of them when the wording drifted.
    if (declared = declared_problem)
      return result(declared.code, 1.0, declared.retryable?, "The step reported this failure as #{declared.label}.",
                    provenance: declared.provenance, problem_evidence: declared.evidence)
    end

    case
    when no_changes_produced?
      # A no-op agent run is a work/prompt outcome, not an infrastructure
      # failure. Retrying the identical attempt is unlikely to produce a diff.
      result("no_changes_produced", 1.0, false, "The agent completed without producing repository changes.")
    when provider_usage_limit?
      result(ProviderUsageLimit::CLASSIFICATION, 0.95, false, "The provider or model usage limit is exhausted.")
    when command_span_sequence_collision?
      result("database_lock", 0.90, true, "Command-span telemetry hit a transient sequence collision while recording concurrent run output.")
    when rate_limited?
      result("rate_limited", 0.90, true, "The run hit an external rate limit.")
    when workspace_clone_timeout?
      result("workspace_clone_timeout", 0.95, true, "The workflow workspace clone timed out before producing a usable checkout.")
    when source_snapshot_base_ref_unavailable?
      result("source_snapshot_base_ref_unavailable", 1.0, false, "The recorded source snapshot base ref was deleted and neither its parent merge commit nor the default branch resolves.")
    # ImmutableSourceCheckout wraps GitRunner::GitError so transport evidence
    # must win before the generic source-snapshot infrastructure category.
    # A dependency install (`npm ci`, `bundle install`) that lost its registry
    # connection: network noise, not the job's code and not provider auth.
    when prepare_network_transient?
      result("prepare_network_transient", 0.90, true, "A dependency install lost its connection to the package registry; retry once the network recovers.")
    when git_transport_transient?
      result("git_transport_transient", 0.90, true, "The Git remote was temporarily unreachable or interrupted; retry the operation through the bounded workflow retry path.")
    when workspace_lost?
      result("workspace_lost", 0.95, true, "The workflow's workspace directory disappeared while the step ran; a fresh workflow recreates it.")
    when github_connection_transient?
      result("github_api_transient", 0.90, true, "The request to GitHub never got a response (connection failed, reset or timed out); retry once GitHub is reachable.")
    when source_snapshot_metadata_invalid?
      result("source_snapshot_metadata_invalid", 0.95, true, "Workflow source snapshot setup failed; transient transport failures may succeed on retry.")
    when storage_unavailable?
      result("storage_unavailable", 0.95, true, "Active Storage is temporarily unavailable; retry after the storage backend recovers.")
    when process_memory_limit_exceeded?
      result("process_memory_limit_exceeded", 0.99, true, "A subprocess exceeded its cgroup memory ceiling and the kernel killed its process group.")
    # Before the text inference below: the exception itself says the worker
    # lost the database, and unrelated log text -- a no-capable-worker hold
    # quoting a "timed out" environment check -- must not turn that into a
    # timeout, nor the absence of any text into an application error.
    when database_connection_lost?
      result("worker_died", 0.95, true, "The worker lost its database connection while the run was active (a worker restart, network drop, or database failover); the step is retried on a worker that can reach the database.")
    when timeout?
      result("timeout", 0.85, true, "The run failed because an operation timed out.")
    when provider_prompt_too_long?
      result("provider_prompt_too_long", 0.95, false, "The provider rejected the request because the prompt exceeded the model context budget.")
    when muse_rules_context_too_large?
      result("muse_rules_context_too_large", 1.0, false, "Muse refused to start because the workspace rules file exceeds its startup context limit.")
    when provider_auth_expired?
      result("provider_auth_expired", 0.95, false, "The provider authentication token expired and needs operator reauthorization.")
    when provider_content_refused?
      result(ProviderContentRefusal::CLASSIFICATION, 0.95, true,
             "The provider refused to work on this content. Retrying the same session repeats the refusal; the step has to run on a different provider.")
    when provider_model_unsupported?
      result(ProviderModelUnsupported::CLASSIFICATION, 0.95, false,
             "The provider refused the model it was asked for. Retrying cannot help; the run has to go to a provider or model that accepts it.")
    when provider_policy_refusal?
      result(ProviderPolicyRefusal::CLASSIFICATION, 0.98, false,
             "The provider refused the request under its policy. Retrying the same reviewer cannot help.")
    # New Syrus-owned agent invocation failures declare Problems in
    # Steps::Base#run_agent; the agent outcome every adapter sets is the only
    # sidecar signal read here, never agent prose.
    when mcp_sidecar?
      result("mcp_sidecar_failure", 0.75, true, "The agent sidecar failed or disconnected.")
    when process_died_during_macos_worker_update?
      result("worker_died", 0.98, true, "The worker or agent process disappeared while its macOS worker was draining or updating.")
    when process_died_under_resource_pressure?
      result("worker_died_under_resource_pressure", 0.95, true, "The worker or agent process disappeared while the host was under critical resource pressure; retry after admission pressure settles.")
    when agent_gave_up_waiting?
      result("agent_gave_up_waiting", 0.90, true, "The agent ended the turn with no repository diff while expecting a background command or ScheduleWakeup to continue the same Step Run.")
    when process_died?
      result("worker_died", 0.95, true, "The worker or agent process disappeared while the run was active.")
    when agent_resume_unavailable?
      result("agent_resume_unavailable", 0.90, true, "The provider resume session was unavailable; retry without provider resume.")
    # Legacy/external text fallback: PR-open and merge-train steps now declare
    # these Problems at the raise site; these branches keep historical rows and
    # raw GitHub/git messages classifiable.
    when branch_diverged?
      result("branch_diverged", 0.95, false, "The PR branch changed before Syrus could push this workflow.")
    when empty_commit?
      result("empty_commit", 0.85, false, "A git commit or amend was rejected because it would be empty (not a corrupt workspace).")
    when git_auth_denied?
      result("provider_auth_or_config", 0.80, false, "The provider authentication or configuration was invalid.")
    when git_state_corrupt?
      result("git_state_corrupt", 0.85, false, "The workspace git state was corrupt or unsafe.")
    when max_turns?
      result("agent_max_turns", 0.90, false, "The agent stopped after reaching the configured turn limit.")
    when argument_list_too_long?
      result("agent_invocation_too_large", 0.90, false, "The agent command line exceeded the OS argument-size limit (the prompt is too large to pass on argv; it must be sent over stdin).")
    when auth_or_config?
      result("provider_auth_or_config", 0.80, false, "The provider authentication or configuration was invalid.")
    when pr_open_no_commits_between?
      result(
        "pr_open_no_commits_between",
        0.90,
        true,
        "GitHub rejected PR creation because the pushed branch had no commits against base; retry from the last mutation checkpoint before PR publication."
      )
    when validation_or_user_error?
      result("validation_or_user_error", 0.75, false, "The run failed on validation or user-supplied input.")
    when provider_transient?
      result("provider_transient", 0.75, true, "The provider failed transiently.")
    # Prepare/Grader declare disk_full from their captured output; this reads
    # only a raw Errno::ENOSPC from Syrus's own process.
    when disk_full?
      result("disk_full", 0.90, true, "The run failed because the worker disk was full (e.g. Errno::ENOSPC); this is transient infrastructure capacity, not a code defect.")
    when database_lock?
      result("database_lock", 0.80, true, "The run failed during transient database contention, timeout, or connection exhaustion.")
    when provider_turn_failed?
      result("provider_transient", 0.65, true, "The provider reported a generic failed turn; retrying should rerun the same step.")
    when git_failure?
      result("git_failure", 0.70, false, "A git operation failed.")
    else
      result(UNCLASSIFIED, UNCLASSIFIED_CONFIDENCE, false, "The run failed with an unclassified application error.")
    end
  end

  private

  attr_reader :run

  def result(classification, confidence, retryable, reason, provenance: :inferred, problem_evidence: nil)
    Result.new(
      provenance: provenance,
      problem_evidence: problem_evidence.presence,
      classification: classification,
      confidence: confidence,
      retryable: retryable,
      reason: reason,
      diagnostic_summary: diagnostic_summary,
      classifier_inputs: classifier_inputs
    )
  end

  # The Problem the failing step emitted, when it emitted one. Resolved through
  # the registry rather than trusted verbatim, so a code that no longer exists
  # falls back to inference instead of raising on the failure path.
  def declared_problem
    code = diagnostic&.problem_code
    return nil if code.blank?

    # A row written before provenance was recorded does not know how its code
    # was found, and must not be read as structured.
    provenance = Problem.provenance_name(diagnostic.problem_provenance) || "inferred"
    Problem.resolve(code, evidence: (diagnostic.problem_evidence || {}).to_h.symbolize_keys, provenance: provenance)
  end

  def rate_limited?
    ProviderRateLimitEvidence.direct?(run)
  end

  def command_span_sequence_collision?
    diagnostic&.error_class.to_s.match?(/ActiveRecord::RecordInvalid|ActiveRecord::RecordNotUnique/) &&
      text_match?(/Sequence has already been taken|CommandSpan|command span/i)
  end

  def provider_usage_limit?
    return true if run.agent_outcome.to_s == ProviderUsageLimit::OUTCOME
    return false unless ProviderUsageLimit.run_can_exhaust_provider?(run)

    text = provider_terminal_log_text
    return false if text.blank? || ProviderUsageLimit.inconclusive?(text)

    ProviderUsageLimit::LegacyText.detect?(text)
  end

  def timeout?
    if %w[grader preflight_grader].include?(run.step&.kind.to_s)
      return true if run.agent_outcome.to_s.match?(/timeout|timed_out/)
      return true if diagnostic&.error_class.to_s.match?(/Timeout/)
      return true if spawned_processes.any? { |process| %w[timed_out silent_timed_out].include?(process.outcome) }
      # Steps::Grader now says so outright when it killed the grader on time.
      # The inferential signals below stay as the fallback for runs recorded
      # before that, and for kills it cannot see.
      return true if text_match?(/grader \S+ timed out|no failing example (?:was )?reported|without reporting a failing example|slow[- ]but[- ]passing grader/i)

      return GraderFailureSignal.timeout_like_step?(run.step)
    end

    # Structured signals only. The text of an agent's tool output ("Net::ReadTimeout"
    # from the code under test) is not evidence that this run timed out.
    run.agent_outcome.to_s.match?(/timeout|timed_out/) ||
      diagnostic&.error_class.to_s.match?(/Timeout/) ||
      spawned_processes.any? { |process| %w[timed_out silent_timed_out].include?(process.outcome) }
  end

  def workspace_clone_timeout?
    spawned_processes.any? do |process|
      process.kind == "git" &&
        process.outcome.in?(%w[timed_out silent_timed_out]) &&
        process.command.to_s.match?(/\bgit\s+clone\b/)
    end
  end

  def source_snapshot_metadata_invalid?
    diagnostic&.error_class.to_s.match?(/WorkflowSourceSnapshots::InfrastructureStateError/)
  end

  def source_snapshot_base_ref_unavailable?
    diagnostic&.error_class.to_s == "WorkflowSourceSnapshots::BaseRefUnavailableError"
  end

  def storage_unavailable?
    diagnostic&.error_class.to_s.match?(/JobAttachmentContext::StorageUnavailable/)
  end

  def provider_prompt_too_long?
    ProviderPromptTooLong.outcome?(run.agent_outcome) ||
      text_match?(/prompt is too long|context.*too long|maximum context|context length|ran out of room in the model's context window/i)
  end

  def provider_policy_refusal?
    ProviderPolicyRefusal.outcome?(run.agent_outcome)
  end

  def provider_auth_expired?
    return false if run.agent_provider.blank?

    ProviderAuthFailure.detect?(provider_failure_text)
  end

  def provider_content_refused?
    return false if run.agent_provider.blank?

    run.agent_outcome == ProviderContentRefusal::OUTCOME ||
      ProviderContentRefusal.detect?(provider_failure_text)
  end

  def provider_model_unsupported?
    return false if run.agent_provider.blank?

    run.agent_outcome == ProviderModelUnsupported::OUTCOME ||
      ProviderModelUnsupported.detect?(provider_failure_text)
  end

  def process_died?
    run.agent_outcome == "worker_died" ||
      diagnostic&.error_class.to_s.match?(/ProcessPrunedError/) ||
      spawned_processes.any? { |process| %w[aliveness_failed stopped operator_killed].include?(process.outcome) }
  end

  def process_memory_limit_exceeded?
    spawned_processes.any? { |process| process_cgroup_oom_kill?(process) }
  end

  # Read from the recorded exception only (DatabaseConnectionLoss), never from
  # step output. RunJob also stamps `worker_died` when the worker could not
  # reach the database at all mid-run.
  def database_connection_lost?
    return false unless diagnostic

    DatabaseConnectionLoss.lost?(diagnostic.error_class, recorded_database_error_number) ||
      (run.agent_outcome == AutoRetryAttempt::WORKER_DIED_CLASSIFICATION &&
        diagnostic.error_class.to_s.in?(DatabaseConnectionLoss::UNREACHABLE_ERROR_CLASS_NAMES))
  end

  def recorded_database_error_number
    (diagnostic.problem_evidence || {}).to_h[DatabaseConnectionLoss::ERROR_NUMBER_EVIDENCE_KEY]
  end

  def process_cgroup_oom_kill?(process)
    process_cgroup_oom_kill_count(process).positive?
  end

  def process_cgroup_oom_kill_count(process)
    cgroup = process.resource_attribution.to_h["cgroup"].to_h
    return 0 unless cgroup["state"].to_s == "applied"

    events = cgroup["memory_events"].to_h
    count = events["oom_kill"].to_i
    return count if count.positive?

    cgroup["memory_events_after"].to_h["oom_kill"].to_i
  end

  # Deliberately excludes a run that died during a rolling deploy, even when
  # the host genuinely was at 100% CPU.
  #
  # A deploy does both halves of this at once: it drains workers with SIGTERM,
  # killing whatever they were running, and it spikes CPU and IO across every
  # node while images pull and pods start and die. So the run dies *because* of
  # the deploy, and the deploy's own load is what makes host_pressure_level
  # read "critical" -- which downgrades a retryable `worker_died` into a
  # non-retryable resource casualty and strands the Job for good. It is
  # self-reinforcing: the heavier the rollout, the more runs it kills and the
  # more of them it marks unretryable.
  #
  # Two Jobs both died that way in the 08:25-08:27 Eastern
  # rollout on 2026-09-06, recorded as `cpu 100.0% >= 98%` and
  # `IO pressure 72.66% >= 50%`.
  #
  # Erring toward retryable is the safe direction: a retry is bounded by the
  # attempt budget, where a wrong "not retryable" is permanent.
  def process_died_under_resource_pressure?
    process_died? &&
      run.run_resource_summary&.host_pressure_level == "critical" &&
      !deploy_rollover_near_failure?
  end

  # Two distinct worker versions with pods starting around the failure means a
  # rollout was in flight; steady state only ever has one. Cheaper and less
  # brittle than reasoning about which pod the run was on and whether its exit
  # was graceful -- the reaper stamps finished_at for SIGKILLs too, so that
  # signal cannot tell a deploy from an OOM.
  def deploy_rollover_near_failure?
    return @deploy_rollover_near_failure if defined?(@deploy_rollover_near_failure)

    moment = run.finished_at || run.updated_at
    @deploy_rollover_near_failure =
      if moment.blank?
        false
      else
        InstanceVersion
          .where(role: "worker")
          .where(started_at: (moment - DEPLOY_ROLLOVER_WINDOW)..(moment + DEPLOY_ROLLOVER_WINDOW))
          .distinct
          .pluck(:version)
          .compact
          .uniq
          .size > 1
      end
  rescue StandardError => e
    Rails.logger.warn("[RunFailureClassifier] could not check for a deploy rollover: #{e.class}: #{e.message}")
    @deploy_rollover_near_failure = false
  end

  def process_died_during_macos_worker_update?
    process_died? && macos_worker_update_near_failure?
  end

  def macos_worker_update_near_failure?
    return @macos_worker_update_near_failure if defined?(@macos_worker_update_near_failure)

    moment = run.finished_at || run.updated_at
    @macos_worker_update_near_failure =
      if moment.blank?
        false
      else
        MacosWorkerDrain
          .where("drain_started_at BETWEEN :from AND :to OR update_started_at BETWEEN :from AND :to OR force_terminate_at BETWEEN :from AND :to OR failed_at BETWEEN :from AND :to OR completed_at BETWEEN :from AND :to", from: moment - DEPLOY_ROLLOVER_WINDOW, to: moment + DEPLOY_ROLLOVER_WINDOW)
          .where(identity_predicate_for_macos_update)
          .exists?
      end
  rescue StandardError => e
    Rails.logger.warn("[RunFailureClassifier] could not check for a macOS worker update: #{e.class}: #{e.message}")
    @macos_worker_update_near_failure = false
  end

  def identity_predicate_for_macos_update
    clauses = []
    values = {}
    if run.workflow&.worker_storage_key.present?
      clauses << "worker_storage_key = :worker_storage_key"
      values[:worker_storage_key] = run.workflow.worker_storage_key
    end
    if run.workflow&.worker_hostname.present?
      clauses << "hostname = :hostname"
      values[:hostname] = run.workflow.worker_hostname
    end
    hostnames = spawned_processes.map(&:hostname).compact_blank.uniq
    if hostnames.any?
      clauses << "hostname IN (:hostnames)"
      values[:hostnames] = hostnames
    end

    clauses.empty? ? "1=1" : [ clauses.join(" OR "), values ]
  end

  def provider_turn_failed?
    run.agent_provider.present? && run.agent_outcome.to_s == "turn_failed"
  end

  def agent_gave_up_waiting?
    diagnostic&.error_class.to_s.match?(/Steps::Base::AgentGaveUpWaiting/)
  end

  def branch_diverged?
    diagnostic&.error_class.to_s.match?(/Steps::PrOpen::BranchDiverged/)
  end

  def agent_resume_unavailable?
    text_match?(/no stored rollout JSONL|no rollout found|thread\/resume failed|No conversation found|does not have a canonical rollout filename/i)
  end

  # Declared at the raise site by FailureProblems::Git for new rows. Rows
  # recorded before that read only the GitError's own output (the diagnostic
  # message, which is git's stderr), never agent or tool log text.
  def empty_commit?
    git_error_diagnostic? && FailureProblems::Git.empty_commit_output?(diagnostic.error_message)
  end

  def git_error_diagnostic?
    diagnostic&.error_class.to_s.match?(/GitRunner::GitError/)
  end

  # Remote transport failures can happen during any operation that contacts
  # the server, including prepare's ls-remote, clone and fetch. This must be
  # checked before git_state_corrupt?, which matches GitRunner::GitError by
  # class alone. Explicitly exclude permanent remote and semantic failures so
  # coincidental transport wording cannot spend the bounded retry budget.
  PREPARE_NETWORK_ERROR_PATTERN = /\b(?:ECONNRESET|ETIMEDOUT|ECONNREFUSED|EAI_AGAIN|ENOTFOUND|ENETUNREACH|EHOSTUNREACH)\b|socket hang up|npm error network|Gem::RemoteFetcher::(?:FetchError|UnknownHostError)|Net::OpenTimeout|Could not fetch specs from|could not resolve host|connection reset by peer/i

  def prepare_network_transient?
    diagnostic&.error_class.to_s.match?(/Steps::Base::StepFailed/) &&
      text_match?(/prepare command failed/i) &&
      text_match?(PREPARE_NETWORK_ERROR_PATTERN)
  end

  def git_transport_transient?
    return false unless diagnostic&.error_class.to_s.match?(/GitRunner::GitError|WorkflowSourceSnapshots::InfrastructureStateError/)

    # The failing command's own output -- a GitError's message carries its
    # command, exit status and stderr; the immutable-checkout wrapper quotes
    # it. Reading every recent log line let an unrelated earlier fetch's
    # "couldn't find remote ref" veto a GitHub 500 on the push that failed.
    GitTransportErrors.transient?(diagnostic.error_message)
  end

  # Legacy fallback for rows recorded before FailureProblems::Workspace
  # declared it at the source: the spawn's chdir into the workspace root
  # raised ENOENT. Only the root itself -- ENOENT on a path inside it can be
  # the change's own doing.
  def workspace_lost?
    diagnostic&.error_class.to_s == "Errno::ENOENT" &&
      FailureProblems::Workspace.workflow_root(diagnostic.error_message).present?
  end

  # Legacy fallback for rows recorded before FailureProblems::GithubApi
  # declared these at the source. A Faraday connection error to GitHub used to
  # be retried only because its backtrace ran through `Timeout.timeout`.
  def github_connection_transient?
    names = FailureProblems::GithubApi::CONNECTION_ERRORS.map(&:name)
    names.include?(diagnostic&.error_class.to_s) && FailureProblems::GithubApi.github_host?(diagnostic.error_message)
  end

  def git_state_corrupt?
    run.agent_outcome == "git_state_corrupt" ||
      diagnostic&.error_class.to_s.match?(/AgentBrokeGitState/)
  end

  def max_turns?
    run.agent_outcome == "error_max_turns"
  end

  # Provider configuration failures declare provider_auth_or_config at the
  # raise site (AgentProviders::ConfigurationError) and git auth refusals
  # declare git_auth_denied via FailureProblems::Git. There is deliberately no
  # free-text fallback: exception messages can carry agent, tool or external
  # service text ("403 Forbidden", "permission denied").
  def auth_or_config?
    diagnostic&.error_class.to_s.match?(/AgentProviders::ConfigurationError/) || git_auth_denied?
  end

  # A GitError whose own output is git's authentication refusal. Checked before
  # the coarse GitError => git_state_corrupt rule so a refused credential is not
  # reported as a corrupt workspace.
  def git_auth_denied?
    git_error_diagnostic? && FailureProblems::Git.auth_denied_output?(diagnostic.error_message)
  end

  def argument_list_too_long?
    diagnostic&.error_class.to_s.match?(/Errno::E2BIG/) ||
      text_match?(/Errno::E2BIG|argument list too long/i)
  end

  def validation_or_user_error?
    diagnostic&.error_class.to_s.match?(/ActiveRecord::RecordInvalid|ActiveModel::ValidationError|ArgumentError|URI::InvalidURIError|Octokit::UnprocessableEntity/)
  end

  def pr_open_no_commits_between?
    run.step&.kind.to_s == "pr_open" &&
      diagnostic&.error_class.to_s.match?(/Octokit::UnprocessableEntity/) &&
      text_match?(/No commits between/i)
  end

  def provider_transient?
    return true if diagnostic&.error_class.to_s.match?(OCTOKIT_TRANSIENT_ERROR_CLASS)
    return false if run.agent_provider.blank?
    return true if run.agent_outcome.to_s == "server_error"

    provider_transient_text.match?(%r{
      overloaded|
      temporar(?:y|ily)|
      transient|
      retry\ later|
      serviceunavailable|
      service\ unavailable|
      bad[\s_]*gateway|
      gateway\ timeout|
      connection\ reset|
      connection\ refused|
      network\ error|
      failed\ to\ refresh\ available\ models|
      failed\ to\ decode\ models\ response|
      unknown\ variant\ [`'"]?max[`'"]?|
      (?:status|http|code)\s*[:=]?\s*5\d\d|
      :\s+5\d\d\s+-|
      5xx
    }ix)
  end

  # Decided from the exception Syrus's own process raised, never from log or
  # test output: an agent's SQLite spec printing "database is locked" or
  # "no such table:" is a failure in the code under test. The Mysql2 vendor
  # error number is captured at the raise site (FailureProblems::Database).
  def database_lock?
    diagnostic&.error_class.to_s.match?(/Deadlocked|LockWaitTimeout|StatementTimeout|ConnectionNotEstablished|ConnectionTimeoutError|SQLite3::BusyException/)
  end

  def disk_full?
    diagnostic&.error_class.to_s == "Errno::ENOSPC"
  end

  def mcp_sidecar?
    run.agent_outcome == "mcp_sidecar_failed"
  end

  def no_changes_produced?
    run.agent_outcome == "no_changes_produced" ||
      diagnostic&.error_class.to_s == "Steps::Base::NoChangesProduced"
  end

  def muse_rules_context_too_large?
    run.agent_outcome == "muse_rules_context_too_large"
  end

  def git_failure?
    diagnostic&.error_class.to_s.include?("Git")
  end

  def diagnostic_text
    [diagnostic&.error_class, diagnostic&.error_message].compact.join("\n")
  end

  def text_match?(pattern)
    searchable_text.match?(pattern)
  end

  def searchable_text
    @searchable_text ||= [
      run.agent_outcome,
      diagnostic&.error_class,
      diagnostic&.error_message,
      diagnostic&.error_backtrace,
      diagnostic&.repo_snapshot&.dig("run_outcome"),
      diagnostic&.repo_snapshot&.dig("workflow_failure_reason"),
      system_logs.map(&:chunk)
    ].flatten.compact.join("\n")
  end

  def rate_limit_searchable_text
    provider_terminal_log_text
  end

  def provider_failure_text
    [
      run.agent_outcome,
      diagnostic&.error_class,
      diagnostic&.error_message,
      diagnostic&.error_backtrace,
      system_logs.map(&:chunk)
    ].flatten.compact.join("\n")
  end

  # Only Syrus's own `system` log lines are classifier input. Every other kind
  # carries text the agent or a tool wrote ("resolved the merge conflict", a
  # `git status` "nothing to commit", a curl "403 Forbidden"), so an allowlist
  # keeps legacy, plugin-provided and future kinds out by default.
  def system_logs
    recent_logs.select { |log| log.kind.to_s == "system" }
  end

  def provider_terminal_log_text
    provider_terminal_log_chunks.join("\n")
  end

  def provider_terminal_log_chunks
    recent_logs.map(&:chunk).select { |chunk| ProviderUsageLimit::LegacyText.provider_terminal_text?(chunk) }
  end

  def diagnostic_summary
    bits = []
    bits << "#{diagnostic.error_class}: #{diagnostic.error_message}" if diagnostic
    bits << "agent_outcome=#{run.agent_outcome}" if run.agent_outcome.present?
    bits << "trigger=#{run.trigger_kind}"
    bits << "step=#{run.step&.kind}" if run.step
    bits.join(" | ").truncate(1_000)
  end

  def classifier_inputs
    {
      "run_id" => run.id,
      "run_state" => run.state,
      "trigger_kind" => run.trigger_kind,
      "agent_provider" => run.agent_provider,
      "agent_outcome" => run.agent_outcome,
      "step_kind" => run.step&.kind,
      "workflow_id" => run.workflow_id,
      "workflow_trigger_kind" => run.workflow&.trigger_kind,
      "workflow_state" => run.workflow&.state,
      "workflow_failure_reason" => run.workflow&.failure_reason,
      "host_pressure_level" => run.run_resource_summary&.host_pressure_level,
      "host_pressure_reasons" => run.run_resource_summary&.host_pressure_reasons,
      "deploy_rollover_near_failure" => deploy_rollover_near_failure?,
      "macos_worker_update_near_failure" => macos_worker_update_near_failure?,
      "diagnostic_id" => diagnostic&.id,
      "error_class" => diagnostic&.error_class,
      "error_message" => diagnostic&.error_message&.truncate(500),
      "job_log_kinds" => recent_logs.map(&:kind).compact,
      "spawned_process_outcomes" => spawned_processes.map(&:outcome).compact.uniq,
      "spawned_process_cgroup_states" => spawned_processes.map { |process| process.resource_attribution.to_h.dig("cgroup", "state") }.compact.uniq,
      "spawned_process_cgroup_oom_kills" => spawned_processes.sum { |process| process_cgroup_oom_kill_count(process) }
    }
  end

  def diagnostic
    @diagnostic ||= run.run_diagnostic
  end

  # The text provider_transient? reads: the outcome and Syrus's own recorded
  # exception, minus Ruby backtrace frames (no log lines at all). A deterministic `mysql2` build
  # failure in prepare was classified transient, and retried a dozen times
  # an hour, because the log held "Bundler::Settings#temporary" (a backtrace
  # frame) and Syrus's own "deferred landing after a transient failure" --
  # which, once written, made every later failure of the Job look transient.
  BACKTRACE_FRAME = /\.rb:\d+:in\b/
  # Output tails wrap frames, putting the method label on its own line:
  # ".../settings.rb:159:in" then "'Bundler::Settings#temporary'".
  WRAPPED_BACKTRACE_FRAME = /\.rb:\d+:in\s*['`][^'`\n]*'/

  def provider_transient_text
    @provider_transient_text ||= [
      run.agent_outcome,
      diagnostic&.error_class,
      diagnostic&.error_message,
      []
    ].flatten.compact.join("\n")
      .gsub(WRAPPED_BACKTRACE_FRAME, "")
      .lines.grep_v(BACKTRACE_FRAME).join
  end

  def recent_logs
    @recent_logs ||= begin
      logs = if run.association(:job_logs).loaded?
        run.job_logs
      else
        run.job_logs.reorder(sequence: :desc).limit(RECENT_LOG_LIMIT).to_a.reverse
      end
      logs.last(RECENT_LOG_LIMIT)
    end
  end

  def spawned_processes
    @spawned_processes ||= begin
      return [] unless run.respond_to?(:spawned_processes)

      processes = if run.association(:spawned_processes).loaded?
        run.spawned_processes
      else
        run.spawned_processes.recent_or_active.to_a
      end
      processes.sort_by { |process| process.finished_at || process.started_at || Time.at(0) }
    end
  end
end
