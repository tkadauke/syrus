class Problem
  # The shared failure vocabulary (workflow-engine-v3 primitive A).
  #
  # One event used to be renamed on every hop between control planes. A push
  # rejected because the remote branch moved was `branch_diverged` to
  # RunFailureClassifier, `remote_branch_advanced_rebase_conflict` to the Step
  # detail a Workflows::Try branch matches on, and `branch_diverged_pr_open` to
  # WorkEngine::Reconciler -- four names, one event, and nothing checking the
  # translations.
  #
  # This registry is the single set of codes. Every plane keeps the name it
  # already writes, but each of those names is declared here as an alias of one
  # canonical code, so the relationship is data instead of convention.
  #
  # `scope` says what the problem is about, which is what decides who can act
  # on it:
  #   :run       -- this attempt failed; a retry is meaningful
  #   :step      -- this step failed in a way a sibling branch can handle
  #   :workflow  -- the whole attempt is invalid; restarting is the unit
  #   :unit      -- a multi-member WorkUnit is wrong; rebuilding is the unit
  #   :external  -- the world outside Syrus moved; nothing local to retry
  #
  # `default_remediation` is the action taken when no more specific override
  # applies. It names an action from the closed set primitive B introduces; A1
  # only records it, so nothing reads it yet -- the current remediation paths
  # are untouched. Seeding it now is what makes B a table lookup rather than a
  # second inventory.
  #
  # `origin` declares which handler families can produce the code. It lets
  # recovery exhaustiveness checks apply universal, agent, git, GitHub,
  # prepare, handler-declared, and workflow-level failures without maintaining
  # another parallel list.
  module Kind
    SCOPES = %i[run step workflow unit external].freeze
    ORIGINS = %i[any_run agentic git github_api prepare declared_only workflow].freeze

    # The closed action set from primitive B. Recorded, not yet dispatched on.
    REMEDIATIONS = %i[
      retry_step resume_step repair_with insert branch skip advance
      restart_workflow restart_grade_loop rerun_iteration rebuild_unit
      defer preempt escalate fail
    ].freeze

    Entry = Data.define(:code, :scope, :retryable, :default_remediation, :origin,
                        :failure_codes, :issue_kinds, :label) do
      def initialize(code:, scope:, retryable:, default_remediation:, origin:,
                     failure_codes: [], issue_kinds: [], label: nil)
        raise ArgumentError, "unknown problem scope=#{scope.inspect}" unless SCOPES.include?(scope)
        raise ArgumentError, "unknown remediation=#{default_remediation.inspect}" unless REMEDIATIONS.include?(default_remediation)
        raise ArgumentError, "unknown problem origin=#{origin.inspect}" unless ORIGINS.include?(origin)

        super(
          code: code.to_s,
          scope: scope,
          retryable: !!retryable,
          default_remediation: default_remediation,
          origin: origin,
          # Names other planes already write for this same problem.
          failure_codes: Array(failure_codes).map(&:to_s).freeze,
          issue_kinds: Array(issue_kinds).map(&:to_s).freeze,
          label: label || code.to_s.humanize
        )
      end

      # Every string that resolves to this problem, canonical code included.
      def aliases = ([ code ] + failure_codes + issue_kinds).freeze
    end

    BUILT_IN_ENTRIES = [
      # -- Infrastructure the run happened to land on -------------------------
      Entry.new(origin: :any_run, code: "worker_died", scope: :run, retryable: true,
                default_remediation: :retry_step,
                issue_kinds: %w[stale_running_run missed_worker_death_auto_retry]),
      Entry.new(origin: :any_run, code: "worker_died_under_resource_pressure", scope: :run, retryable: true,
                default_remediation: :retry_step,
                label: "Worker died under resource pressure"),
      Entry.new(origin: :any_run, code: "process_memory_limit_exceeded", scope: :run, retryable: true,
                default_remediation: :retry_step,
                label: "Process memory limit exceeded"),
      Entry.new(origin: :any_run, code: "timeout", scope: :run, retryable: true, default_remediation: :retry_step,
                failure_codes: %w[timed_out silent_timed_out]),
      Entry.new(origin: :any_run, code: "database_lock", scope: :run, retryable: true, default_remediation: :retry_step),
      Entry.new(origin: :any_run, code: "database_capacity", scope: :run, retryable: true, default_remediation: :retry_step),
      Entry.new(origin: :any_run, code: "schema_version_skew", scope: :run, retryable: true, default_remediation: :retry_step),
      Entry.new(origin: :any_run, code: "disk_full", scope: :external, retryable: true,
                default_remediation: :defer,
                label: "Disk full"),
      Entry.new(origin: :any_run, code: "storage_unavailable", scope: :external, retryable: true,
                default_remediation: :defer,
                label: "Storage unavailable"),
      Entry.new(origin: :git, code: "git_transport_transient", scope: :external, retryable: true,
                default_remediation: :defer,
                failure_codes: %w[push_remote_transient],
                label: "Git transport temporarily unavailable"),
      Entry.new(origin: :prepare, code: "prepare_network_transient", scope: :external, retryable: true,
                default_remediation: :retry_step,
                label: "Package registry temporarily unreachable"),
      # Declared by FailureProblems::Prepare when an install fails because the
      # worker lacks a system library, header or executable. Not the change's
      # failure: the worker is recorded as unable to run that repository's
      # work (WorkerEnvironmentGap), so the step is retried in place on
      # another worker, or holds on `no_capable_worker` when none is left.
      Entry.new(origin: :prepare, code: "worker_environment_missing", scope: :external, retryable: true,
                default_remediation: :defer,
                label: "Worker is missing a required system dependency"),
      # Declared by FailureProblems::GithubApi from Octokit's error class and
      # HTTP status. Separate from provider_transient, which feeds the agent
      # provider circuit breaker: a GitHub outage is not a provider outage.
      Entry.new(origin: :github_api, code: "github_api_transient", scope: :external, retryable: true,
                default_remediation: :retry_step,
                label: "GitHub API temporarily unavailable"),
      Entry.new(origin: :github_api, code: "github_api_rate_limited", scope: :external, retryable: true,
                default_remediation: :defer,
                label: "GitHub API rate limited"),

      # -- The workspace ------------------------------------------------------
      Entry.new(origin: :any_run, code: "workspace_checkout_invalid", scope: :run, retryable: true,
                default_remediation: :retry_step),
      Entry.new(origin: :any_run, code: "workspace_clone_timeout", scope: :run, retryable: true,
                default_remediation: :retry_step),
      # The worker's kernel refused the workspace preparation lock itself
      # (macOS flock returning ENOTSUP), not another holder: infrastructure,
      # and the next attempt takes the lock.
      Entry.new(origin: :any_run, code: "workspace_lock_unavailable", scope: :run, retryable: true,
                default_remediation: :retry_step,
                label: "Workspace lock unavailable"),
      # The workflow's workspace directory vanished under a running step (the
      # spawn's chdir raised ENOENT on the root). Infrastructure, not the
      # change; a fresh workflow recreates the checkout.
      Entry.new(origin: :any_run, code: "workspace_lost", scope: :workflow, retryable: true,
                default_remediation: :restart_workflow,
                label: "Workflow workspace lost"),
      Entry.new(origin: :any_run, code: "workspace_recovery_failed", scope: :workflow, retryable: true,
                default_remediation: :restart_workflow,
                issue_kinds: %w[workspace_missing],
                label: "Workspace recovery failed"),
      Entry.new(origin: :any_run, code: "source_snapshot_metadata_invalid", scope: :workflow, retryable: true,
                default_remediation: :restart_workflow,
                label: "Source snapshot metadata invalid"),
      Entry.new(origin: :any_run, code: "source_snapshot_base_ref_unavailable", scope: :workflow, retryable: false,
                default_remediation: :escalate,
                label: "Source snapshot base ref unavailable"),
      Entry.new(origin: :git, code: "git_state_corrupt", scope: :workflow, retryable: false,
                default_remediation: :restart_workflow),
      Entry.new(origin: :git, code: "git_failure", scope: :run, retryable: false, default_remediation: :escalate),
      # Declared by FailureProblems::Git from the failed command's own output.
      Entry.new(origin: :git, code: "git_conflict", scope: :step, retryable: false, default_remediation: :escalate,
                label: "Git conflict"),
      Entry.new(origin: :git, code: "git_ref_missing", scope: :external, retryable: false, default_remediation: :escalate,
                label: "Git ref missing"),
      Entry.new(origin: :git, code: "git_auth_denied", scope: :external, retryable: false, default_remediation: :escalate,
                label: "Git access denied"),
      # Declared by FailureProblems::Prepare: a setup command failed twice for a
      # reason in its own output that a retry cannot change -- a native
      # extension that will not build, a missing system library, a lockfile
      # that does not resolve, a missing executable.
      Entry.new(origin: :prepare, code: "prepare_install_failed", scope: :run, retryable: false,
                default_remediation: :escalate,
                label: "Dependency install failed"),
      Entry.new(origin: :git, code: "empty_commit", scope: :step, retryable: false, default_remediation: :advance),

      # -- The agent and its provider ----------------------------------------
      Entry.new(origin: :agentic, code: "agent_gave_up_waiting", scope: :run, retryable: true,
                default_remediation: :resume_step),
      Entry.new(origin: :agentic, code: "agent_resume_unavailable", scope: :run, retryable: true,
                default_remediation: :retry_step),
      Entry.new(origin: :agentic, code: "agent_max_turns", scope: :run, retryable: false, default_remediation: :escalate),
      Entry.new(origin: :agentic, code: "repair_budget_exhausted", scope: :run, retryable: false,
                default_remediation: :escalate, label: "Break-glass repair budget exhausted"),
      Entry.new(origin: :agentic, code: "agent_invocation_too_large", scope: :run, retryable: false,
                default_remediation: :escalate),
      Entry.new(origin: :agentic, code: "muse_rules_context_too_large", scope: :run, retryable: false,
                default_remediation: :escalate,
                label: "Muse rules context too large"),
      Entry.new(origin: :agentic, code: "missing_required_tool_call", scope: :run, retryable: true,
                default_remediation: :retry_step),
      Entry.new(origin: :agentic, code: "stdin_race_failed", scope: :run, retryable: true, default_remediation: :retry_step),
      Entry.new(origin: :agentic, code: "mcp_sidecar_failure", scope: :run, retryable: true, default_remediation: :retry_step),
      Entry.new(origin: :agentic, code: "run_job_crashed", scope: :run, retryable: true, default_remediation: :retry_step),
      Entry.new(origin: :agentic, code: "no_changes_produced", scope: :run, retryable: false, default_remediation: :escalate,
                label: "Agent produced no changes"),
      Entry.new(origin: :agentic, code: "provider_transient", scope: :run, retryable: true, default_remediation: :retry_step),
      # The agent executable never started: it or a path it needs is missing
      # on this worker. Retrying in place repeats it, so it escalates instead.
      Entry.new(origin: :agentic, code: "agent_start_failed", scope: :external, retryable: false,
                default_remediation: :escalate, label: "Agent could not start"),
      Entry.new(origin: :agentic, code: "provider_auth_expired", scope: :external, retryable: false,
                default_remediation: :escalate),
      Entry.new(origin: :agentic, code: "provider_auth_or_config", scope: :external, retryable: false,
                default_remediation: :escalate),
      Entry.new(origin: :agentic, code: "run_invocation_ended", scope: :run, retryable: false,
                default_remediation: :escalate,
                label: "Agent outlived its run"),
      Entry.new(origin: :agentic, code: "provider_model_unsupported", scope: :external, retryable: false,
                default_remediation: :escalate),
      Entry.new(origin: :agentic, code: "provider_content_refused", scope: :run, retryable: true,
                default_remediation: :retry_step),
      Entry.new(origin: :agentic, code: "provider_policy_refusal", scope: :external, retryable: false,
                default_remediation: :escalate,
                label: "Provider policy refusal"),
      Entry.new(origin: :agentic, code: "provider_prompt_too_long", scope: :run, retryable: false,
                default_remediation: :escalate),
      Entry.new(origin: :agentic, code: "provider_usage_limit", scope: :external, retryable: true,
                default_remediation: :defer),
      Entry.new(origin: :agentic, code: "rate_limited", scope: :external, retryable: true, default_remediation: :defer),

      # -- The work itself ----------------------------------------------------
      Entry.new(origin: :declared_only, code: "grader_failure", scope: :step, retryable: false,
                default_remediation: :repair_with),
      # A required grader timed out again on the tree and selection it had
      # already timed out on (GraderTimeoutEscalation). Regrading the same
      # tree answers the same way, so it is repaired, not retried.
      Entry.new(origin: :declared_only, code: "grader_timeout_repeated", scope: :step, retryable: false,
                default_remediation: :repair_with,
                label: "Grader timed out repeatedly"),
      Entry.new(origin: :declared_only, code: "review_execution_unavailable", scope: :run, retryable: false,
                default_remediation: :escalate,
                label: "Review execution unavailable"),
      Entry.new(origin: :declared_only, code: "review_evidence_capture_failed", scope: :run, retryable: true,
                default_remediation: :retry_step,
                label: "Review evidence capture failed"),
      Entry.new(origin: :declared_only, code: "review_evidence_mismatch", scope: :workflow, retryable: false,
                default_remediation: :restart_workflow,
                label: "Review evidence mismatch"),
      Entry.new(origin: :declared_only, code: "review_evidence_stale", scope: :workflow, retryable: false,
                default_remediation: :restart_workflow,
                label: "Review evidence stale"),
      Entry.new(origin: :declared_only, code: "review_evidence_verification_failed", scope: :run, retryable: true,
                default_remediation: :retry_step,
                label: "Review evidence verification failed"),
      Entry.new(origin: :declared_only, code: "coworker_memory_persistence_failed", scope: :run, retryable: true,
                default_remediation: :retry_step,
                label: "Coworker memory persistence failed"),
      Entry.new(origin: :declared_only, code: "validation_or_user_error", scope: :run, retryable: false,
                default_remediation: :escalate),
      Entry.new(origin: :any_run, code: "syrus_defect", scope: :run, retryable: false,
                default_remediation: :retry_step, label: "Syrus code defect"),
      Entry.new(origin: :any_run, code: "application_error", scope: :run, retryable: false,
                default_remediation: :escalate,
                issue_kinds: %w[repeated_failure_circuit_open]),

      # -- The world moved underneath us -------------------------------------
      #
      # The plan's worked example: three planes, three names, one event.
      Entry.new(origin: :git, code: "branch_diverged", scope: :external, retryable: false,
                default_remediation: :branch,
                failure_codes: %w[remote_branch_advanced_rebase_conflict],
                issue_kinds: %w[branch_diverged_pr_open stale_branch_diverged_workflow]),
      Entry.new(origin: :declared_only, code: "awaiting_stable_base", scope: :external, retryable: true,
                default_remediation: :defer,
                label: "Awaiting stable base"),
      # Replaying finished stacked work onto its restacked parent conflicted.
      # Retrying the same mechanical rebase conflicts again, so it is handled
      # by pr_open's agent conflict-resolution branch, not by a retry.
      Entry.new(origin: :git, code: "stack_base_rebase_conflict", scope: :external, retryable: false,
                default_remediation: :branch),
      # The replay onto the restacked parent applied cleanly, but the combined
      # tree fails the review-phase graders: the child's work is incompatible
      # with the parent's new commits. Retrying the same replay fails the same
      # way, so it is repaired by pr_open's branch (replay, landing_fix grade
      # loop, publish), not by a retry or a wait.
      Entry.new(origin: :declared_only, code: "stack_base_validation_failed", scope: :external, retryable: false,
                default_remediation: :branch,
                label: "Stack base validation failed"),
      # A solo landing's base moved after its grade and the clean rebase onto
      # it produced a tree no grader saw. Retrying the merge would merge it
      # ungraded, so the merge step's Try branch re-grades the rebased head.
      Entry.new(origin: :declared_only, code: "landing_base_moved_regrade", scope: :external, retryable: false,
                default_remediation: :branch,
                label: "Landing base moved; re-grading"),
      Entry.new(origin: :github_api, code: "github_push_protection", scope: :external, retryable: false,
                default_remediation: :escalate),
      Entry.new(origin: :github_api, code: "github_api_rejected", scope: :external, retryable: false,
                default_remediation: :escalate,
                label: "GitHub API rejected the request"),
      Entry.new(origin: :github_api, code: "pr_open_no_commits_between", scope: :external, retryable: true,
                default_remediation: :restart_workflow),
      Entry.new(origin: :workflow, code: "break_glass_invalid_state", scope: :workflow, retryable: false,
                default_remediation: :escalate, label: "Break-glass repair failed validation"),
      Entry.new(origin: :declared_only, code: "publication_target_changed", scope: :step, retryable: false,
                default_remediation: :escalate,
                label: "Confirmed publication target changed"),
      Entry.new(origin: :github_api, code: "pr_open_validated_head_lost", scope: :step, retryable: true,
                default_remediation: :retry_step,
                label: "PR publication lost validated head"),
      Entry.new(origin: :declared_only, code: "merge_train_rebase_conflict", scope: :unit, retryable: false,
                default_remediation: :escalate),
      Entry.new(origin: :declared_only, code: "landing_validation_unproven", scope: :unit, retryable: true,
                default_remediation: :restart_workflow,
                label: "Landing validation unproven"),
      Entry.new(origin: :declared_only, code: "merge_train_rebuild_required", scope: :unit, retryable: false,
                default_remediation: :rebuild_unit,
                failure_codes: %w[merge_train_base_moved]),
      Entry.new(origin: :declared_only, code: "rebase_cap_reached", scope: :unit, retryable: false,
                default_remediation: :escalate,
                label: "Rebase attempt cap reached"),

      # -- Declared at the raise site that knows (no text read) --------------
      #
      # The grade loop's collect step found neither graders nor any evidence
      # that the fanout skipped them on purpose. Nothing was graded, so the
      # loop is rerun; it was once recorded as a worker death.
      Entry.new(origin: :declared_only, code: "grader_fanout_empty", scope: :step, retryable: true,
                default_remediation: :restart_grade_loop,
                label: "Grader fanout produced no graders"),
      # Publication refused a rebased branch because the latest coding handoff
      # fix is not on it. The same refusal repeats on every rebase until the
      # fix is restored, so it is not retried.
      Entry.new(origin: :declared_only, code: "handoff_fix_missing", scope: :step, retryable: false,
                default_remediation: :escalate,
                label: "Latest handoff fix missing from the branch"),
      # An agent rebase finished with HEAD where it started: nothing was
      # rebased. Decided by comparing the two SHAs, not by reading output.
      Entry.new(origin: :declared_only, code: "rebase_no_progress", scope: :step, retryable: false,
                default_remediation: :escalate,
                label: "Rebase did not move HEAD"),
      # The base branch advanced between two reads inside one step (base
      # refresh resolved it, then fetched a different commit). Evidence names
      # the SHAs on both sides; running the step again follows the new base.
      Entry.new(origin: :declared_only, code: "base_moved", scope: :external, retryable: true,
                default_remediation: :retry_step,
                label: "Base branch moved during the step"),
      # Another run holds the provider's login-refresh lock and the wait for
      # it ran out. The login is fine; it is only busy.
      Entry.new(origin: :agentic, code: "codex_login_refresh_busy", scope: :external, retryable: true,
                default_remediation: :defer,
                label: "Provider login refresh is busy"),
      # The branch a workspace must clone or check out is not on the remote.
      Entry.new(origin: :git, code: "base_branch_missing", scope: :external, retryable: false,
                default_remediation: :escalate,
                label: "Base branch missing on the remote"),
      # A workflow requires a branch at an exact commit that neither the
      # branch nor a checkpoint can supply.
      Entry.new(origin: :git, code: "required_commit_unavailable", scope: :workflow, retryable: false,
                default_remediation: :escalate,
                label: "Required commit unavailable"),

      # -- Workflow topology and retry-loop outcomes -------------------------
      Entry.new(origin: :workflow, code: "loop_exhausted_after_grader_failure", scope: :workflow, retryable: false,
                default_remediation: :repair_with,
                label: "Grader repair loop exhausted"),
      Entry.new(origin: :workflow, code: "grader_loop_no_progress", scope: :workflow, retryable: false,
                default_remediation: :repair_with,
                label: "Grader repair loop made no progress"),
      Entry.new(origin: :workflow, code: "landing_repair_budget_exhausted", scope: :workflow, retryable: false,
                default_remediation: :repair_with,
                label: "Landing repair budget exhausted"),
      Entry.new(origin: :workflow, code: "landing_repair_no_progress_exhausted", scope: :workflow, retryable: false,
                default_remediation: :repair_with,
                label: "Landing repair made no progress"),
      Entry.new(origin: :workflow, code: "landing_repair_flaky_retry_exhausted", scope: :workflow, retryable: true,
                default_remediation: :retry_step,
                label: "Landing repair infrastructure retries exhausted"),
      Entry.new(origin: :workflow, code: "required_review_budget_exhausted", scope: :workflow, retryable: false,
                default_remediation: :escalate,
                label: "Required review budget exhausted"),
      Entry.new(origin: :workflow, code: "uncleared_retry_until_barrier_after_success", scope: :workflow, retryable: false,
                default_remediation: :escalate,
                label: "Retry barrier remained after success"),
      Entry.new(origin: :workflow, code: "pr_publication_missing_after_success", scope: :workflow, retryable: true,
                default_remediation: :retry_step,
                label: "PR publication missing after success"),
      Entry.new(origin: :workflow, code: "no_runnable_steps_after_cancellation", scope: :workflow, retryable: false,
                default_remediation: :escalate,
                label: "No runnable steps after cancellation"),
      Entry.new(origin: :workflow, code: "terminal_descendant_failed_after_success", scope: :workflow, retryable: false,
                default_remediation: :escalate,
                label: "Terminal descendant failed after success")
    ].freeze

    REGISTRY = Syrus::KindRegistry.new(
      built_in: BUILT_IN_ENTRIES, entry_class: Entry, provider_method: :problem_kinds, key: :code,
      extension_point: :problem_provider,
      validate_plugin_entry: lambda { |provider, attrs|
        namespace = provider.problem_namespace.to_s
        namespace.match?(/\A[a-z][a-z0-9_]*\z/) && attrs.fetch(:code).to_s.start_with?("#{namespace}.")
      }
    )

    def self.entries = REGISTRY.entries
    def self.by_code = REGISTRY.by_key

    module_function

    def values = by_code.keys.freeze

    def fetch(code)
      by_code.fetch(code.to_s) do
        raise ArgumentError, "unknown problem code=#{code.inspect}"
      end
    end

    def exists?(code) = by_code.key?(code.to_s)

    # Resolves any plane's name for a problem -- canonical code, the
    # `failure_code` a Step stamps for a Try branch, or a reconciler issue
    # kind -- to the one entry. Returns nil for a name no plane has declared,
    # so callers can fall back rather than raise on an unmapped string.
    def resolve(name)
      alias_index[name.to_s]
    end

    def alias_index
      REGISTRY.derive(:alias_index) do |entries|
        entries.each_with_object({}) do |entry, index|
          entry.aliases.each { |name| index[name] = entry }
        end.freeze
      end
    end

    def scope_for(code) = fetch(code).scope
    def retryable?(code) = fetch(code).retryable
    def default_remediation_for(code) = fetch(code).default_remediation
  end
end
