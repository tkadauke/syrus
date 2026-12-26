module Steps
  # First step in Initial / Retry / PrFeedback / CiFailure
  # workflows. Runs deterministic setup work in the workspace
  # BEFORE handing off to the agent — package-manager installs
  # mostly (`bundle install`, `npm ci`, etc.) so the agent doesn't
  # burn turns/tokens watching dependencies download.
  #
  # Source of commands: RepoPrepPlan reads `.syrus.yml` from the
  # repo root, falls back to auto-detect on common lockfile
  # signals. Empty plan = step succeeds with a one-line "nothing
  # to do" message — chain shape stays uniform across workflows
  # whether or not the repo opts in.
  #
  # Per-command timeout caps a hung install so the workflow can
  # fail loudly instead of pegging the worker thread until the
  # reaper trips.
  class Prepare < Base
    recovers :worker_environment_missing, with: :retry_step, automatic: true,
             session: :fresh, target: :self, guidance: :none
    recovers :git_transport_transient, with: :retry_step, automatic: true,
             session: :fresh, target: :self, guidance: :none
    recovers :validation_or_user_error, with: :escalate, automatic: false,
             session: :fresh, target: :self, guidance: :none
    PER_COMMAND_TIMEOUT = 10.minutes.to_i
    MISE_INSTALL_TIMEOUT = 5.minutes.to_i
    OUTPUT_TAIL_BYTES = 8.kilobytes

    # Universal mise triggers, recognized regardless of registered plugins.
    # Per-language version-pin filenames (.ruby-version, .node-version, etc.)
    # come from each enabled :prepare_detector plugin's `mise_version_file`
    # instead of a hardcoded list here.
    UNIVERSAL_MISE_VERSION_FILES = %w[
      .tool-versions
      .mise.toml
    ].freeze

    # Mirror of AgentInvocation::ENV_FORWARD. Prep commands
    # run with EXACTLY this env (unsetenv_others: true) so the
    # worker pod's BUNDLE_PATH=/usr/local/bundle, BUNDLE_DEPLOYMENT=1,
    # BUNDLE_WITHOUT="development:test", RAILS_ENV=production, etc.
    # don't leak into a `bundle install` that's supposed to install
    # the target repo's gems (incl. test gems) into the workspace.
    # Same posture the agent gets — predictable, repo-independent.
    #
    # sccache's S3-backend and SCCACHE_BASEDIRS config is NOT in this list --
    # see BuildCache::StepEnvironment (:step_environment plugin) and
    # plugins/build_cache/docs/syrus_docs/sccache_build_cache.md for what's
    # forwarded and why SCCACHE_BASEDIRS stays off by default.
    BASE_ENV_FORWARD = %w[
      HOME USER LOGNAME PATH TERM LANG LC_ALL LC_CTYPE TZ HOSTNAME TMPDIR SHELL
      MISE_DATA_DIR
    ].freeze

    # Plugins whose tooling needs configuration inside step subprocesses
    # contribute their own ENV names through :step_environment. Resolved per
    # call rather than frozen into a constant so enabling or disabling a plugin
    # takes effect without a restart.
    def self.prep_env_forward
      plugin_keys = Syrus::PluginRegistry.providers_for(:step_environment).flat_map do |provider|
        result = Syrus::PluginInvocation.call(
          extension_point: :step_environment, provider:, operation: :forwarded_env_keys, on_decline: []
        ) do
          Array(provider.forwarded_env_keys).map(&:to_s)
        end
        Array(Syrus::PluginInvocation.value(result))
      end

      (BASE_ENV_FORWARD + plugin_keys).uniq.freeze
    end

    # Companion to .prep_env_forward for values a plugin computes per scope
    # rather than merely names to copy through from the worker pod's own ENV
    # (see Syrus::Plugin::StepEnvironment#extra_env) -- a per-Workflow daemon
    # port, say. `scope` is a PrepareScope: workflow Steps build one with
    # PrepareScope.for_workflow, and non-Workflow callers like
    # ChatWorkspacePrepareJob build one with PrepareScope.for_chat_session.
    # Optional on the provider; most :step_environment providers only need
    # #forwarded_env_keys.
    def self.prep_extra_env(scope:, workspace_path:)
      Syrus::PluginRegistry.providers_for(:step_environment).each_with_object({}) do |provider, env|
        next unless provider.respond_to?(:extra_env)

        computed = Syrus::PluginInvocation.call(
          extension_point: :step_environment, provider:, operation: :extra_env, on_decline: {}
        ) do
          provider.extra_env(scope: scope, workspace_path: workspace_path)
        end
        computed = Syrus::PluginInvocation.value(computed)
        env.merge!(Hash(computed).transform_keys(&:to_s).transform_values(&:to_s)) if computed.present?
      end
    end

    def call
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      clear_stale_failure_details!
      workspace.setup
      # Fork base handling is no longer per-Job: fork Jobs branch off the
      # upstream's default directly (Job#base_on_upstream_default?), and keeping
      # the fork's own default fresh is a standalone scheduled concern
      # (ForkSyncService / SyncForkJob), not something prepare does.
      run_mise_install if mise_version_file?
      record_detected_plugins!
      log_target_graph_diagnostics!
      plan = RepoPrepPlan.for(workspace.path)

      log("[prepare] source: #{plan.source}")
      log("[prepare] note: #{plan.note}") if plan.note
      fail_on_plan_error!(plan) if plan.error?
      check_worker_environment!(plan)

      if plan.commands.empty?
        log("[prepare] no commands to run; skipping")
        record_prepared_workspace!(plan)
        record_reuse_outcome!(plan, "skipped", started_at)
        return
      end

      plan.commands.each_with_index do |cmd, i|
        log("[prepare] (#{i + 1}/#{plan.commands.size}) $ #{cmd}")
        next if run_shell(cmd, guessed: plan.guessed?)

        # Reached only on a soft-failed *guessed* command (an explicit
        # .syrus.yml command raises instead). Stop running further
        # auto-detected commands and hand the workspace to the agent
        # as-is — the agent can add a `.syrus.yml prepare:` list or fix
        # the lockfile from inside the run.
        log("[prepare] guessed setup command failed — handing off to the agent without it. " \
            "Add a .syrus.yml `prepare:` list (or fix the lockfile) to take control of setup.")
        return
      end

      log("[prepare] all commands completed successfully")
      record_prepared_workspace!(plan)
      record_reuse_outcome!(plan, "rebuilt", started_at)
    end

    private

    def record_reuse_outcome!(plan, outcome, started_at)
      WorkspaceReuseOutcomes::Recorder.record(
        run: run,
        kind: "prepare",
        outcome: outcome
      ) do
        {
          prepare_fingerprint: PreparedWorkspaceArchive.prepare_fingerprint_for(plan, path: workspace.path),
          duration_seconds: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
        }
      end
    end

    STALE_FAILURE_KEYS = %w[prepare_failure mise_install_failure].freeze

    # A retry reopens and reuses the same Step *and* Workflow record, only
    # adding a new Run (see RetryFailedStepEnqueuer#reopen_step!, which never
    # resets `workflow.artifacts`), so a failure recorded by an earlier
    # attempt on both step.details and workflow.artifacts otherwise survives
    # a later attempt that succeeds. On the UI side that kept showing "setup
    # failed before the agent started" on top of the step panel long after a
    # retry had fixed it; on the workflow side, GraderFanout/PreflightGraderFanout's
    # `prepared_workspace_matches_current_plan?` treats a present
    # `workflow.artifact("prepare_failure")` as a permanent veto against
    # publishing the prepared-workspace archive for distributed grader reuse,
    # so a stale artifact silently disables that fast path forever. Clear both
    # copies of both failure keys before this attempt runs so stale detail
    # from a prior Run never outlives it; a fresh failure this attempt
    # re-records them.
    def clear_stale_failure_details!
      step.with_lock do
        if step.details.is_a?(Hash) && STALE_FAILURE_KEYS.any? { |key| step.details.key?(key) }
          step.update!(details: step.details.except(*STALE_FAILURE_KEYS))
        end
      end

      workflow.delete_artifacts!(*STALE_FAILURE_KEYS)
    end

    def record_prepared_workspace!(plan)
      artifact = {
        "source" => plan.source,
        "note" => plan.note,
        "guessed" => plan.guessed?,
        "commands" => plan.commands,
        "prepare_fingerprint" => PreparedWorkspaceArchive.prepare_fingerprint_for(plan, path: workspace.path),
        "prepared_at" => Time.current.iso8601
      }.compact
      PreparedWorkspaceState.new(workspace.path).record!(plan.commands)
      workflow.set_artifact!("prepared_workspace", artifact)
    end

    # `bash -c` so quoting / pipelines / && in commands work.
    # cwd = workspace path. Env scrubbed via PREP_ENV_FORWARD +
    # unsetenv_others. Streams stdout+stderr (popen2e merges them)
    # into JobLog one line at a time so the operator can watch the
    # install live. Hard timeout via a watcher thread that SIGTERMs
    # the process tree if it exceeds the budget.
    # Returns true on success. On failure: a guessed (auto-detected)
    # command records a soft failure and returns false so the chain
    # continues to the agent; an explicit `.syrus.yml` command raises
    # StepFailed so the operator sees their config break loudly.
    # Dependency installs are idempotent and their failures are often ordering
    # or network noise rather than a broken manifest, so a failed command gets
    # one more attempt before it counts. The motivating case: `bundle install
    # --jobs 4` can start building llhttp-ffi's native extension before the
    # `ffi` gem it needs *at build time* has finished installing -- a race in
    # gem ordering, not a problem with the lockfile. It cost a production Job a landing
    # and its approval, and the identical command succeeds on a second run
    # because the first left the missing gem installed. A genuinely broken
    # manifest still fails, just one attempt later.
    def run_shell(cmd, guessed:)
      outcome = attempt_shell(cmd)
      return true if outcome == :ok

      # A timeout is not a race -- the command is genuinely too slow, and a
      # second attempt would just spend PER_COMMAND_TIMEOUT again. Only retry a
      # command that actually failed.
      if outcome == :failed
        log("[prepare] command failed; retrying once (setup commands are idempotent, " \
            "and install failures are often ordering or network noise)")
        return true if attempt_shell(cmd) == :ok
      end

      failure = PrepareNetworkProbe.attach(@last_prepare_failure)
      if guessed
        record_prepare_soft_failure!(failure)
        false
      else
        record_prepare_failure!(failure)
        message = prepare_failure_message(failure)
        # Decided here, from this command's exit status, direct probes and its
        # own output tail, rather than downstream from the Run's logs: the
        # classifier
        # used to read a gem named `timeout` as a timed-out install and a
        # wrapped backtrace frame as a transient provider failure.
        problem = FailureProblems::Prepare.for(
          failure,
          missing_tool: ToolProbe.missing_for(
            failure, env: env, mounts: ProcessRunner.mounts(workspace.path), run: run, workflow: workflow
          )
        )
        raise StepFailed, message unless problem

        fail_with!(problem.code, message, evidence: problem.evidence)
      end
    end

    # Runs the command once. Returns :ok, :failed, or :timed_out; on failure
    # stashes the payload in @last_prepare_failure so the caller reports the
    # *final* attempt rather than the first.
    def attempt_shell(cmd)
      buffer = new_log_buffer
      tail = +""
      result = ProcessRunner.new(
        env: env,
        command: [ "bash", "-c", cmd ],
        mounts: ProcessRunner.mounts(workspace.path),
        network: "prepare",
        timeout: PER_COMMAND_TIMEOUT,
        kind: "prepare",
        run: run,
        workflow: workflow,
        on_output_chunk: ->(chunk) {
          append_output_tail(tail, chunk, max_bytes: OUTPUT_TAIL_BYTES)
          stream_buffered_chunk(buffer, chunk)
        }
      ).run
      flush_log_buffer(buffer)
      publish_command_completed!(step_kind: "prepare", label: cmd)

      return :ok if result.success? && !result.timed_out

      @last_prepare_failure = prepare_failure_payload(cmd, result, tail)
      result.timed_out ? :timed_out : :failed
    end

    def prepare_failure_payload(cmd, result, tail)
      {
        "command" => cmd,
        "workdir" => workspace.path.to_s,
        "exit_status" => result.exit_status,
        "timed_out" => result.timed_out?,
        "stopped" => result.stopped?,
        "operator_killed" => result.operator_killed?,
        "aliveness_failed" => result.aliveness_failed?,
        "duration_s" => result.duration_s&.round(2),
        "output_tail" => compact_output_tail(tail)
      }
    end

    def record_prepare_failure!(failure)
      step.update!(details: (step.details || {}).merge("prepare_failure" => failure))
      workflow.set_artifact!("prepare_failure", failure)
      log("[prepare] failure: #{prepare_failure_message(failure)}")
    end

    # Records what this repository's prepare plan needs from a worker, so
    # routing keeps the repository's later work off workers that fail those
    # checks (WorkerEnvironmentSmoke::Requirements). When this worker's own
    # smoke report already says it cannot run the plan, an explicit plan stops
    # here naming the failed check -- instead of `bundle install` failing
    # minutes later with a compiler error that reads like a broken lockfile.
    # A guessed plan only warns: its commands soft-fail anyway.
    def check_worker_environment!(plan)
      needs = WorkerEnvironmentSmoke::RepositoryNeeds.detect(workspace.path, commands: plan.commands)
      WorkerEnvironmentSmoke::RepositoryNeeds.record!(repository, needs)
      report = WorkerCapabilities.current.fetch(:diagnostics, {})[WorkerEnvironmentSmoke::DIAGNOSTIC_KEY]
      failures = WorkerEnvironmentSmoke.blocking_failures(report, needs)
      return if failures.empty?

      reasons = WorkerEnvironmentSmoke.failure_reasons(report, failures)
      summary = reasons.map { |name, reason| reason.present? ? "#{name}: #{reason}" : name }.join("; ")
      if plan.guessed?
        log("[prepare] warning: this worker failed environment checks the guessed plan needs (#{summary})")
        return
      end

      failure = {
        "command" => plan.source,
        "workdir" => workspace.path.to_s,
        "exit_status" => nil,
        "timed_out" => false,
        "stopped" => false,
        "operator_killed" => false,
        "aliveness_failed" => false,
        "worker_hostname" => SyrusVersion.hostname,
        "environment_check_failures" => reasons,
        "message" => summary
      }
      record_prepare_failure!(failure)
      # The worker's defect, not the change's: retried in place on a worker
      # that passes these checks (or held until one does).
      fail_with!(:worker_environment_missing, prepare_failure_message(failure),
                 evidence: { command: plan.source, failed_checks: failures, error_line: summary })
    end

    def fail_on_plan_error!(plan)
      failure = {
        "command" => plan.source,
        "workdir" => workspace.path.to_s,
        "exit_status" => nil,
        "timed_out" => false,
        "stopped" => false,
        "operator_killed" => false,
        "aliveness_failed" => false,
        "configuration_error" => true,
        "message" => plan.error
      }
      record_prepare_failure!(failure)
      fail_with!(:validation_or_user_error, prepare_failure_message(failure),
                 evidence: { configuration_error: true, source: plan.source })
    end

    # Same record shape as a hard failure, tagged `soft` so the UI can
    # frame it as "Syrus skipped a guessed step" rather than "setup
    # failed before the agent started" — the agent does still run.
    def record_prepare_soft_failure!(failure)
      soft = failure.merge("soft" => true)
      step.update!(details: (step.details || {}).merge("prepare_failure" => soft))
      workflow.set_artifact!("prepare_failure", soft)
      log("[prepare] WARNING (guessed command, non-fatal): #{prepare_failure_message(failure)}")
    end

    def prepare_failure_message(failure)
      if failure["configuration_error"]
        return "invalid prepare configuration in #{failure["command"]} at #{failure["workdir"]}: #{failure["message"]}"
      end
      if failure["environment_check_failures"].present?
        return "worker #{failure["worker_hostname"]} cannot run this repository's prepare plan; " \
          "failed environment checks: #{failure["message"]}"
      end

      status = if failure["timed_out"]
        "timed out after #{PER_COMMAND_TIMEOUT}s"
      elsif failure["operator_killed"]
        "operator killed"
      elsif failure["stopped"]
        "stopped"
      elsif failure["aliveness_failed"]
        "process disappeared"
      else
        "exit #{failure["exit_status"] || "unknown"}"
      end

      message = "prepare command failed (#{status}) in #{failure["workdir"]}: #{failure["command"]}"
      tail = failure["output_tail"].to_s
      return message if tail.blank?

      "#{message}\nOutput tail:\n#{tail}"
    end

    # Read `io` until EOF, batching writes into JobLog. Active streams flush
    # only when the buffer reaches LOG_FLUSH_MAX_BUF; the IO.select timeout
    # shrinks toward the next eligible flush deadline so quiet streams still
    # flush promptly.
    def stream_buffered(io)
      buffer = new_log_buffer
      loop do
        timeout = next_log_flush_timeout(buffer[:content], buffer[:last_flush])
        ready, = IO.select([ io ], nil, nil, timeout)

        unless ready
          flush_log_buffer(buffer) if log_flush_ready?(buffer[:content], buffer[:last_flush])
          next
        end

        begin
          stream_buffered_chunk(buffer, io.read_nonblock(16 * 1024))
        rescue IO::WaitReadable
          next
        rescue EOFError
          break
        end
      end
    ensure
      flush_log_buffer(buffer) if buffer
    end

    def new_log_buffer
      { content: +"", last_flush: Time.current }
    end

    def stream_buffered_chunk(buffer, chunk)
      buffer[:content] << chunk
      flush_log_buffer(buffer) if buffer[:content].bytesize >= LOG_FLUSH_MAX_BUF
    end

    def flush_log_buffer(buffer)
      return if buffer[:content].empty?

      log(buffer[:content].chomp, kind: "system")
      buffer[:content].clear
      buffer[:last_flush] = Time.current
    end

    def next_log_flush_timeout(buffer, last_flush)
      elapsed = Time.current - last_flush
      deadlines = [ LOG_FLUSH_INTERVAL ]
      deadlines << LOG_FLUSH_MIN_GAP if buffer.bytesize >= LOG_FLUSH_BYTES
      timeout = deadlines.min - elapsed
      timeout.positive? ? timeout : 0
    end

    def mise_version_file?
      return true if UNIVERSAL_MISE_VERSION_FILES.any? { |f| workspace.path.join(f).exist? }

      context = Syrus::Plugin::Context::RepoContext.new(repo_path: workspace.path.to_s)
      Syrus::Plugin::Dispatch.call(:ecosystem, :detect_prepare, context)
        .any? { |plan| plan.version_file.present? && workspace.path.join(plan.version_file).exist? }
    end

    def run_mise_install
      log("[prepare] version file detected; running mise install")
      buffer = new_log_buffer
      tail = +""
      result = ProcessRunner.new(
        env: env,
        command: [ "mise", "install" ],
        mounts: ProcessRunner.mounts(workspace.path),
        network: "prepare",
        timeout: MISE_INSTALL_TIMEOUT,
        kind: "prepare",
        run: run,
        workflow: workflow,
        on_output_chunk: ->(chunk) {
          append_output_tail(tail, chunk, max_bytes: OUTPUT_TAIL_BYTES)
          stream_buffered_chunk(buffer, chunk)
        }
      ).run
      flush_log_buffer(buffer)
      return if result.success? && !result.timed_out

      failure = prepare_failure_payload("mise install", result, tail)
      record_mise_install_soft_failure!(failure)
    end

    def record_mise_install_soft_failure!(failure)
      soft = failure.merge("soft" => true)
      step.update!(details: (step.details || {}).merge("mise_install_failure" => soft))
      workflow.set_artifact!("mise_install_failure", soft)
      log("[prepare] WARNING (mise install, non-fatal): #{prepare_failure_message(failure)}")
    end

    def env
      ProcessRunner.forwarded_env(
        self.class.prep_env_forward,
        extra: workspace_dependency_env.merge(
          self.class.prep_extra_env(scope: PrepareScope.for_workflow(workflow), workspace_path: workspace.path)
        )
      )
    end

    # Computed fresh every Run (not cached on Repository) so a repo's
    # language mix never goes stale — a Gemfile added later, a language
    # plugin newly enabled, etc. Cheap: just the file-existence checks
    # :prepare_detector/:preview_provider already implement.
    def record_detected_plugins!
      detected = RepoPluginDetector.for(workspace.path, repository:)
      workflow.set_artifact!("detected_plugins", detected)
      log("[prepare] detected: #{detected.any? ? detected.join(', ') : 'none'}")
      record_plugin_signals!
    end

    # The same pass widened to installed-but-disabled plugins, stamped on the
    # Repository so `Syrus::PluginSignals` can answer "which repos look like
    # Python?" without a clone. Purely a nudge input -- it never gates a Step,
    # which is why a failure here is logged and dropped rather than failing
    # prepare over a suggestion nobody asked for yet.
    def record_plugin_signals!
      observed = RepoPluginDetector.observed_for(workspace.path, repository:)
      repository&.update_columns(
        plugin_signals: observed,
        plugin_signals_observed_at: Time.current
      )
    rescue StandardError => e
      log("[prepare] plugin signal observation skipped: #{e.class}: #{e.message}")
    end

    # Internal TargetGraph diagnostics (DOC-20): compiles the same root
    # `.syrus.yml` legacy sections Steps::Format/Steps::Generate/grader_fanout
    # already read into a TargetGraph and logs a one-line summary, so the
    # graph's source and compiled target labels are debuggable without
    # reading source. Never affects prepare/format/generate/grader behavior --
    # TargetGraph::Compiler#diagnose is diagnostics-only and cannot fail this
    # step.
    def log_target_graph_diagnostics!
      diagnostics = TargetGraph::Compiler.diagnose(workspace.path)
      workflow.set_artifact!("target_graph_diagnostics", diagnostics.to_h)

      if diagnostics.error?
        log("[prepare] target graph compilation failed: #{diagnostics.error}")
      else
        log("[prepare] target graph: source=#{diagnostics.source} " \
            "targets=#{diagnostics.target_labels.size} (#{diagnostics.target_labels.join(', ')})")
      end
    end
  end
end
