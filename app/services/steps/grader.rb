require "shellwords"

module Steps
  # Executes one grader command, captures its output, transitions the
  # Step accordingly. Per-grader-Step replacement for the inner loop
  # that lived in Steps::Grade — one Step per grader instead of one
  # Step per fanout. Grader Step failure does NOT cascade to a
  # workflow fail; StepDispatcher recognizes kind "grader" as a
  # silent-failure kind and advances to the next sibling regardless
  # of outcome. The iteration's grader_collect Step is what
  # aggregates pass/fail and triggers loop iteration if needed.
  #
  # Grader definition (name, command, description, required,
  # timeout_minutes) lives on Step#details — captured at materialize
  # time by Steps::GraderFanout, immutable for this Step. .syrus.yml
  # can evolve over the workflow's lifetime without re-interpreting
  # historical Steps.
  class Grader < Base
    include GradeLoopMember

    recovers :git_transport_transient, with: :rerun_iteration, automatic: true,
             session: :fresh, target: :iteration, guidance: :none

    def self.recovery_loop_role = :fanout_member
    include PrepareTargetExecution

    TIMEOUT_EXIT_CODE = 124
    # `git status` and `git diff` rewrite .git/index opportunistically when
    # they notice stat changes -- read-only commands, writing files. The
    # checkout is materialized from a tree shared with the other graders on
    # this host, so that write is exactly what must not happen; this is the
    # documented way to turn it off, and it is what editors use for the same
    # reason.
    GIT_READ_ONLY_ENV = { "GIT_OPTIONAL_LOCKS" => "0" }.freeze
    # The repository metadata a graded run must leave alone. Directories are
    # compared by their entry names and sizes rather than by content: a
    # reflog append or a new loose ref shows up, without hashing a pack.
    GIT_METADATA_PATHS = %w[HEAD index packed-refs refs logs].freeze
    OUTPUT_INLINE_BYTES = 16 * 1024
    # How many base-retry test identities a Step's details keep per list.
    STORED_RETRY_IDENTITIES = 200
    OUTPUT_CONTEXT_BEFORE_LINES = 8
    OUTPUT_CONTEXT_AFTER_LINES = 24
    OUTPUT_FAILURE_SNIPPET_LIMIT = 6
    OUTPUT_FAILURE_HEAD_SNIPPETS = 2
    DIAGNOSTIC_CAPTURE_MAX_BYTES = 1.megabyte
    # sysexits EX_TEMPFAIL: the grader command's own way of saying "nothing was
    # judged, try again" -- bin/rspec-fast and bin/rspec-ci exit with it when
    # another run holds their checkout. Its output is never read for it.
    TEMPFAIL_EXIT_CODE = 75
    # Lines that match FAILURE_OUTPUT_PATTERN while carrying no diagnostic
    # weight. They matter because only a handful of matches become excerpts:
    # a parallel rspec run prints one "N examples, 0 failures" per worker and
    # a seed warning naming RuntimeError, all of them early and all of them
    # matching, so the snippet budget was spent before reaching the failure.
    # A failing required grader then reported six non-failures and no failure.
    BENIGN_OUTPUT_PATTERN = /
      (
        \b\d+\s+examples?,\s+0\s+failures\b|
        \b0\s+failures,\s+\d+\s+pending\b|
        ^\s*\[seeds\]\s|
        \bwarning:\s|
        \bis\ deprecated\ and\ will\ be\ removed\b
      )
    /ix
    OUTPUT_FAILURE_FOCUSED_BYTES = 28 * 1024
    FAILURE_OUTPUT_PATTERN = /
      (
        \bstuck:|
        \bfailed\s*\(exit\b|
        \bfail(?:ed|ure|ing)?\b|
        \berror\b|
        \bexception\b|
        \btraceback\b|
        \bunknown\b|
        \busage:\s*bin\/simulator\b|
        \bNoMethodError\b|
        \bNameError\b|
        \bArgumentError\b|
        \bRuntimeError\b|
        \bActiveRecord::\w+\b|
        \bMysql2::Error\b|
        \bSegmentation\ fault\b|
        \bNo\ space\ left\ on\ device\b
      )
    /ix
    # Executables (matched on the parsed command's basename, never on free
    # text) that mark a grader as formatter-like.
    FORMATTER_EXECUTABLES = %w[
      usort black ruff rubocop prettier eslint gofmt rustfmt swiftformat ktlint
    ].freeze
    # Two-word formatter invocations: executable => subcommand.
    FORMATTER_SUBCOMMANDS = { "cargo" => "fmt", "mix" => "format" }.freeze
    # Launchers that run the real executable named by the following words.
    FORMATTER_LAUNCHERS = [
      %w[bundle exec], %w[npx], %w[bunx], %w[pnpm exec], %w[pnpm dlx], %w[yarn],
      %w[uv run], %w[poetry run], %w[python -m], %w[python3 -m], %w[env]
    ].freeze
    # A mount with less free space than this at grader exit counts as full.
    DISK_FULL_FREE_BYTES_THRESHOLD = 64.megabytes

    def call
      call_grader
    ensure
      # Upper/work state of a per-step overlay is only needed while the
      # grader runs; collect, retry and rematerialize read the recorded
      # results and rebuild the workspace themselves.
      workspace.release_step_state! if workspace.respond_to?(:release_step_state!)
    end

    def call_grader
      definition = step.details || {}
      name = definition.fetch("name") { raise StepFailed, "grader Step missing details[name]" }
      command = definition.fetch("command") { raise StepFailed, "grader Step missing details[command]" }
      timeout_minutes = (definition["timeout_minutes"] || 15).to_i

      workspace.setup
      validate_workspace_tracked_files!(name: name)

      prepare_target_results = run_prepare_target_dependencies!(definition["prepare_targets"], requested_by: "#{step.kind}:#{name}")
      materialize_grader_inputs!(name: name, definition: definition)

      # Setup takes minutes, and the grader may have been stopped meanwhile: a
      # sibling failing fast (GraderFailFast) or its evidence superseded. A
      # kill request reaches only a process that exists, so without this the
      # command started anyway and ran to the end for a verdict nobody reads.
      ensure_run_still_active!("the grader command")

      log("[grader:#{name}] $ #{command}")

      log_path = grader_log_path(name)
      absolute_log_path = workspace.path.join(log_path)

      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      exit_code = nil
      timed_out = false
      runner_result = nil

      durable_sink, flush = buffered_log_sink
      diagnostic_buffer = +""
      sink = lambda do |chunk, **metadata|
        diagnostic_buffer << chunk.to_s
        diagnostic_buffer.replace(diagnostic_buffer.safe_byteslice(-DIAGNOSTIC_CAPTURE_MAX_BYTES, DIAGNOSTIC_CAPTURE_MAX_BYTES).to_s) if diagnostic_buffer.bytesize > DIAGNOSTIC_CAPTURE_MAX_BYTES
        durable_sink.call(chunk, **metadata)
      end
      span_plan = GraderCommandSpans::Plan.for(command)
      span_recorder = GraderCommandSpans::Recorder.new(
        run: run,
        step: step,
        workflow: workflow,
        plan: span_plan,
        idempotency_scope: "grader:#{step.id}"
      )
      runner_command = span_recorder.wrap(span_plan.shell_command)

      git_status_before = capture_git_status(name: name)
      git_metadata_before = capture_git_metadata_digest

      grade_log, diagnostic_warning = open_grade_log(absolute_log_path, log_path)
      grade_log.binmode
      begin
        runner_result = run_with_span_recording(
          name: name,
          runner_command: runner_command,
          display_command: command,
          timeout_minutes: timeout_minutes,
          span_recorder: span_recorder,
          file: grade_log,
          sink: sink
        )

        timed_out = runner_result.timed_out
        exit_code = timed_out ? TIMEOUT_EXIT_CODE : runner_result.exit_status
        trailing_chunk = span_recorder.flush_visible
        if trailing_chunk.present?
          grade_log.write(trailing_chunk)
          grade_log.flush
          sink.call(trailing_chunk, kind: "grade_log")
        end
        span_recorder.finalize!(
          exit_code: exit_code,
          timed_out: timed_out,
          stopped: runner_result.stopped,
          operator_killed: runner_result.operator_killed
        )

        if timed_out
          timeout_message = "\n[timed out after #{timeout_minutes} minutes]\n"
          grade_log.write(timeout_message)
          log(timeout_message, kind: "grade_log")
          log("[grader:#{name}] timed out after #{timeout_minutes} minutes")
        end
      ensure
        grade_log.close
      end

      flush.call
      publish_command_completed!(step_kind: "grader", label: name)

      record_grader_side_effect_warning!(
        name: name,
        command: command,
        before_status: git_status_before,
        after_status: capture_git_status(name: name)
      )
      record_git_metadata_mutation_warning!(
        name: name,
        command: command,
        before: git_metadata_before,
        after: capture_git_metadata_digest
      )

      # ProcessRunner owns the command lifetime, including the time spent
      # terminating its process group. Use its measurement as the durable
      # grader duration instead of measuring again after log flushing and
      # diagnostic work. The latter made a configured timeout appear to have
      # run substantially longer than the Step/Run timestamps showed.
      duration_s = runner_result&.duration_s || (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at)
      passed = runner_result&.success?

      coverage_output_results = if passed
        GraderCoverageOutputCollector.call(
          run: run,
          workspace_path: workspace.path,
          outputs: definition["coverage_outputs"],
          grader_name: name,
          project_path: definition["project_path"],
          source_snapshot_id: definition["source_snapshot_id"],
          log: ->(message) { log(message) }
        ).map(&:to_h)
      else
        []
      end

      diagnostic_text = "\n[grader:#{name}] failed (exit #{exit_code})\n"
      unless passed
        diagnostic_buffer << diagnostic_text
        append_warning = append_grade_diagnostic(absolute_log_path, log_path, diagnostic_text)
        diagnostic_warning ||= append_warning
      end

      # Snapshot the result onto Step#details after all failure
      # augmentation so fallback readers see the same actionable tail as
      # the workspace log file when the workspace has been pruned.
      log_capture = capture_grade_log(
        absolute_log_path,
        log_path,
        diagnostic_warning: diagnostic_warning,
        fallback_output: diagnostic_buffer
      )
      output_excerpt = log_capture.fetch(:output)
      unexplained_missing_exit = !passed && runner_result && exit_code.nil? &&
        !runner_result.stopped? && !runner_result.operator_killed? && !runner_result.silent_timed_out?
      outcome = GraderOutcome.call(
        details: definition.merge(
          "exit_code" => exit_code,
          "timed_out" => timed_out,
          "silent_timed_out" => runner_result&.silent_timed_out?,
          "stopped" => runner_result&.stopped?,
          "operator_killed" => runner_result&.operator_killed?,
          "log_bytes" => log_capture.fetch(:bytes),
          "output" => output_excerpt,
          "cancelled" => (runner_result&.stopped? || runner_result&.operator_killed?) ? true : nil
        ),
        state: passed ? "succeeded" : "failed",
        run_outcome: unexplained_missing_exit ? "worker_died" : nil
      )
      # Merge onto the Step's current details, not `definition`. That was read
      # at the top of this method, before workspace.setup ran, and the setup
      # writes its own diagnostics onto the Step -- prepare_cache and
      # immutable_source_checkout for an immutable-source grader. Merging onto
      # the stale snapshot silently erased them, so exactly the fields that
      # explain where a grader ran and whether its prepare cache hit were gone
      # by the time anyone read the Step. Same idiom as the other two detail
      # writes in this file.
      step.update!(details: step.reload.details.to_h.merge(
        "prepare_target_results" => prepare_target_results,
        "exit_code" => exit_code,
        "outcome" => outcome.outcome,
        "outcome_reason" => outcome.reason,
        "duration_s" => duration_s.round(1),
        "configured_timeout_s" => timeout_minutes.minutes.to_i,
        "timed_out" => timed_out,
        "silent_timed_out" => runner_result&.silent_timed_out? || false,
        "stopped" => runner_result&.stopped? || false,
        "operator_killed" => runner_result&.operator_killed? || false,
        "process_outcome" => grader_process_outcome(runner_result),
        "log_path" => log_path.to_s,
        "log_bytes" => log_capture.fetch(:bytes),
        "output" => output_excerpt,
        "diagnostic_warnings" => [ log_capture[:warning] ].compact,
        "coverage_output_results" => coverage_output_results
      ))

      record_formatter_like_grader_failure_warning!(
        name: name,
        command: command,
        exit_code: exit_code,
        timed_out: timed_out
      ) unless passed

      run_grader_augmentors!(name: name, command: command) unless passed

      announce_test_output!(name, definition["junit_output"]) if definition["junit_output"].present?

      unless passed
        if unexplained_missing_exit
          fail_with!(
            :worker_died,
            "grader #{name} process disappeared without an exit status",
            evidence: {
              "grader_name" => name,
              "aliveness_failed" => runner_result.aliveness_failed?,
              "stopped" => runner_result.stopped?,
              "operator_killed" => runner_result.operator_killed?,
              "silent_timed_out" => runner_result.silent_timed_out?
            }
          )
        end

        return if accept_failure_by_base_retry?(name: name, definition: definition)

        if disk_nearly_full?
          fail_with!(
            :disk_full,
            "grader #{name} failed because the worker ran out of disk or storage space",
            evidence: { grader_name: name, exit_code: exit_code }
          )
        end

        # A grader that ran out of time and a grader that failed its assertions
        # are different problems with different owners, and they were
        # indistinguishable: both read "failed (exit <code>)", with a timeout
        # showing up as exit 124 or a blank code depending on how it was killed.
        # Over a production day roughly a quarter of grader failures were
        # timeouts, which made "the default branch is red" an unreliable
        # statement -- and the CI-repair gate keys off exactly that. Genuine
        # failures keep their wording byte-for-byte so existing classification
        # and diagnostics are untouched.
        #
        # Both are declared rather than left for the run classifier to read
        # back out of the message: this is the only place that knows which of
        # the two happened.
        if timed_out
          fail_with!(:timeout, "grader #{name} timed out (exit #{exit_code.presence || 'none'})",
                     evidence: { grader_name: name, exit_code: exit_code, timed_out: true })
        end

        # Killed for going quiet rather than for running long: no verdict on
        # the tree either. The wording stays a failure's, as it always was.
        if runner_result&.silent_timed_out?
          fail_with!(:timeout, "grader #{name} failed (exit #{exit_code})",
                     evidence: { grader_name: name, exit_code: exit_code, silent_timed_out: true })
        end

        # The grader's own process exited non-zero: that is the verdict, even
        # when its output mentions a timeout ("Test timed out in 15000ms") or
        # some other process of this Run timed out -- both of which the text
        # classifier used to read as an infrastructure timeout.
        # bin/rspec-fast refuses to share a checkout's SQLite test databases
        # and exits EX_TEMPFAIL. That is contention, not a verdict on the
        # tree, so it is declared from the recorded exit code rather than read
        # back from the output.
        if exit_code.to_i == TEMPFAIL_EXIT_CODE
          fail_with!(:database_lock, "grader #{name} failed because another test run was already active in the same checkout (exit #{exit_code})",
                     evidence: { grader_name: name, exit_code: exit_code, checkout_contention: true })
        end

        stop_round_for_fail_fast!(name, outcome)

        fail_with!(:grader_failure, "grader #{name} failed (exit #{exit_code})",
                   evidence: { grader_name: name, exit_code: exit_code })
      end
    end

    private

    # A fail_fast grader's genuine failure ends its round now rather than when
    # the slowest sibling finishes (GraderFailFast). It never stands in the way
    # of the failure itself: a problem stopping the siblings is logged and the
    # grader fails as it would have.
    def stop_round_for_fail_fast!(name, outcome)
      GraderFailFast.call(step: step, outcome: outcome, log: ->(message) { log(message, kind: "system") })
    rescue StandardError => e
      log("[grader:#{name}] fail_fast: could not stop the round's other graders: #{e.class}: #{e.message}", kind: "system")
    end

    def grader_process_outcome(result)
      return "worker_lost" if result&.aliveness_failed?
      return "operator_killed" if result&.operator_killed?
      return "cancelled" if result&.stopped?
      return "silent_timed_out" if result&.silent_timed_out?
      return "timed_out" if result&.timed_out?
      return "succeeded" if result&.success?

      "failed"
    end

    def materialize_grader_inputs!(name:, definition:)
      GraderInputMaterialization.call(
        repository: repository,
        workflow: workflow,
        step: step,
        run: run,
        grader_name: name,
        grader_definition: definition,
        workspace_path: workspace.path,
        destination_path: definition["runtime_profile_destination"]
      )
    rescue StandardError => e
      log("[grader:#{name}] grader input materializer warning: #{e.class}: #{e.message}")
    end

    # A short workspace is recoverable, and failing on the first look made it
    # look like a dead grader instead. Observed in production: three concurrent
    # graders on one host each materialized a tree missing the last four entries
    # of the prepared layer's readdir order, while a fourth grader built the
    # complete tree from that same layer -- intact and unmodified -- two minutes
    # later. Rebuilding the private copy is what the fourth grader effectively
    # did, so it is tried once before this fails.
    #
    # Only the step's own workspace is rebuilt. The prepared layer is shared by
    # every grader on the host and was intact in every case examined, so it is
    # never invalidated here: doing that to repair one workspace would pull the
    # tree out from under the graders linking against it.
    #
    # The failure message is unchanged when the retry does not help, so existing
    # classification and diagnostics still match it byte-for-byte.
    def validate_workspace_tracked_files!(name:)
      missing_path = first_missing_tracked_file
      return unless missing_path

      rematerialized = rematerialize_workspace_for_missing_file!(name: name, missing_path: missing_path)
      if rematerialized
        missing_path = first_missing_tracked_file
        return unless missing_path
      end

      fail_with!(
        :workspace_checkout_invalid,
        "grader #{name} checkout is missing tracked file: #{missing_path}",
        evidence: {
          "grader_name" => name,
          "missing_path" => missing_path,
          "workspace_path" => workspace.path.to_s,
          "rematerialized" => rematerialized
        }
      )
    end

    # Pinned workflow workspaces have no prepared layer to rebuild from, so they
    # keep the original single-look behaviour.
    def rematerialize_workspace_for_missing_file!(name:, missing_path:)
      return false unless workspace.respond_to?(:rematerialize_step_workspace!)

      log(
        "[grader:#{name}] checkout is missing tracked file #{missing_path}; rebuilding this step's workspace from the prepared layer",
        kind: "system"
      )
      workspace.rematerialize_step_workspace!(reason: "checkout was missing tracked file #{missing_path}")
    end

    def first_missing_tracked_file
      # A user-namespace overlay is invisible from the host; the tree was
      # built from a validated prepared layer.
      return nil if workspace.respond_to?(:namespace_overlay?) && workspace.namespace_overlay?

      output = begin
        GitRunner.new(workflow: workflow).run("ls-files", "-s", "-z", chdir: workspace.path.to_s)
      rescue GitRunner::GitError => e
        fail_with!(
          :workspace_checkout_invalid,
          "grader checkout could not list tracked files: #{e.output.presence || e.message}",
          evidence: { "workspace_path" => workspace.path.to_s }
        )
      end

      output.split("\0").filter_map { |entry| tracked_blob_path(entry) }.find do |relative_path|
        path = workspace.path.join(relative_path)
        !path.file? && !path.symlink?
      end
    end

    def tracked_blob_path(entry)
      metadata, relative_path = entry.split("\t", 2)
      return if relative_path.blank?

      mode = metadata.to_s.split.first
      return if mode == "160000"

      relative_path
    end

    def accept_failure_by_base_retry?(name:, definition:)
      return false unless definition["failures"] == "allow_inherited"
      return false if definition["base_retry"].blank?

      failed_cases = TestEvidenceLookup.failed_test_cases_for(run, name)
      return false if definition["junit_output"].present? && failed_cases.empty?

      base_sha = base_revision_sha
      return false if base_sha.blank?

      retry_result = BaseRevisionRetry.call(
        workflow: workflow,
        grader_step: step,
        base_sha: base_sha,
        failed_cases: failed_cases,
        log: ->(message) { log(message, kind: "system") }
      )
      record_base_retry_result!(retry_result, base_sha: base_sha)

      if retry_result.ran && retry_result.inherited
        accept_failure!(
          adjudicator: "base_revision_retry",
          reason: retry_result.reason,
          evidence: {
            "base_sha" => base_sha,
            "command" => retry_result.command,
            "failed_tests" => failed_cases,
            "base_failed_identities" => retry_result.base_failed_identities
          }
        )
        return true
      end

      # A completed base comparison is evidence about this exact failure and
      # outranks historical reputation. Falling through here used to let a
      # flaky label dismiss a failure the base retry had just identified as
      # introduced by the candidate revision.
      return false if retry_result.ran && retry_result.introduced_failed_identities.any?

      accept_known_flaky_failure?(failed_cases)
    rescue StandardError => e
      log("[grader:#{name}] base-revision retry could not classify the failure: #{e.class}: #{e.message}")
      false
    end

    # `status` is what the Job page reads, and it used to be absent, so the
    # payload's fallback reported every base retry as "completed" -- including
    # the ones that declined before running. "unavailable" is the vocabulary
    # that surface already has for "configured, but produced no comparison",
    # which is exactly what a decline is.
    #
    # The output goes with it: a decline like base_retry_output_not_parseable
    # is only actionable next to what the command actually printed, and
    # dropping it left the reason string as the whole record. Kept to the
    # decline, since a retry that ran reports per-case identities instead.
    def record_base_retry_result!(result, base_sha:)
      step.update!(details: step.details.to_h.merge(
        "base_retry_result" => {
          "ran" => result.ran,
          "status" => result.ran ? "completed" : "unavailable",
          "inherited" => result.inherited,
          "reason" => result.reason,
          "method" => result.method,
          "command" => result.command,
          "base_sha" => base_sha,
          # Bounded, with the full counts beside them: a shard that broke
          # wholesale listed 1,708 introduced cases, and the 373 KB row
          # outgrew MySQL's sort buffer, failing every sorted read of its
          # Workflow's Steps that included it.
          "base_failed_identities" => Array(result.base_failed_identities).first(STORED_RETRY_IDENTITIES),
          "base_failed_count" => Array(result.base_failed_identities).size,
          "introduced_failed_identities" => Array(result.introduced_failed_identities).first(STORED_RETRY_IDENTITIES),
          "introduced_failed_count" => Array(result.introduced_failed_identities).size,
          # Excerpted like every other stored grader output: a full log here
          # once made one Step row larger than MySQL's sort buffer, so every
          # ordered read of its Workflow's Steps failed and the merge train's
          # collector never started.
          "output" => (grader_output_excerpt(result.output.to_s) unless result.ran || result.output.nil?),
          "recorded_at" => Time.current.iso8601
        }.compact
      ))
    end

    def accept_known_flaky_failure?(failed_cases)
      verdict = Adjudicators::KnownFlakyFailure.adjudicate(
        problem: Problem[:grader_failure, evidence: { grader_names: [ step.details.to_h["name"] ] }],
        workflow: workflow,
        step: step,
        base_sha: base_revision_sha
      )
      return false unless verdict.dismiss?

      accept_failure!(
        adjudicator: verdict.adjudicator,
        reason: verdict.reason,
        evidence: verdict.evidence.to_h.merge(
          "failed_tests" => failed_cases,
          "base_comparison" => step.details.to_h["base_retry_result"]
        )
      )
      true
    end

    def accept_failure!(adjudicator:, reason:, evidence:)
      accepted_failure = {
        "adjudicator" => adjudicator,
        "reason" => reason,
        "accepted_at" => Time.current.iso8601,
        "evidence" => evidence
      }
      step.update!(details: step.details.to_h.merge(
        "conclusion" => "warning",
        "accepted_failure" => accepted_failure
      ))
      log("[grader:#{step.details['name']}] accepted failing tests as #{reason}; grader completed with a warning")
    end

    def base_revision_sha
      return workflow.artifact("predicted_base_sha").presence if workflow.trigger_kind.in?(%w[landing_validation merge_train_validation])
      return job.mergeability_base_sha.presence if workflow.trigger_kind.in?(%w[auto_merge external_pr_merge])
      return workflow.artifact("merge_train_base_sha").presence if workflow.trigger_kind == "merge_train"

      base_ref = "origin/#{job.effective_base_branch.presence || repository.default_branch}"
      GitRunner.new.run("merge-base", "HEAD", base_ref, chdir: workspace.path.to_s, env: env).strip.presence
    rescue GitRunner::GitError => e
      log("[grader:#{step.details['name']}] could not resolve base revision for retry: #{e.message}")
      nil
    end

    # ProcessRunner's own guidance is not to put a silent timeout on bursty
    # commands, and a grader is bursty: it opens with `bundle check ||
    # bundle install`, `db:test:prepare` and `rake parallel:prepare`, any of
    # which can go quiet for minutes. So this is deliberately generous rather
    # than tight -- half the command's own budget, never under ten minutes,
    # which leaves every legitimate quiet phase far more room than it needs.
    #
    # What it catches is the pathological case: an rspec worker that finished
    # its examples, printed its summary and then never exited. Two such runs
    # sat in *total* silence for 49.2 minutes before the wall-clock timeout
    # killed them at 60, and both then failed exit 124 on a suite where every
    # example had passed.
    #
    # It is also capped at twenty minutes. Half of a long budget let a hung
    # test worker sit silent for 75 minutes on a sharded suite whose shards
    # finish in ten, and every such hang cost a landing round about ninety
    # minutes. Twenty minutes still clears every legitimate quiet phase, and
    # the stall diagnostic has described the hang well before it fires.
    SILENT_TIMEOUT_FLOOR = 10.minutes
    SILENT_TIMEOUT_CEILING = 20.minutes

    # Long enough that a quiet but healthy phase rarely triggers it, and
    # always well inside the silent timeout so the processes are still there
    # to describe.
    STALL_DIAGNOSTIC_AFTER = 10.minutes

    def silent_timeout_for(timeout_minutes)
      [ [ timeout_minutes.minutes / 2, SILENT_TIMEOUT_CEILING ].min, SILENT_TIMEOUT_FLOOR ].max
    end

    def stall_diagnostic_after(silent_timeout)
      [ STALL_DIAGNOSTIC_AFTER, silent_timeout / 2 ].min
    end

    # Language plugins contribute the environment that makes their processes
    # answer a stall diagnostic (see Ecosystem::StallDiagnosticsPlan).
    def stall_diagnostic_plans(name:, command:)
      context = Syrus::Plugin::Context::GraderContext.new(name:, command:, workspace_path: workspace.path)
      Syrus::Plugin::Dispatch.call(:ecosystem, :stall_diagnostics, context).compact
    rescue StandardError => e
      log("[grader:#{name}] stall diagnostics unavailable: #{e.class}: #{e.message}")
      []
    end

    # Appended rather than replaced: RUBYOPT and NODE_OPTIONS often already
    # carry options the command depends on.
    def env_with_stall_diagnostics(base_env, plans)
      plans.each_with_object(base_env.dup) do |plan, merged|
        plan.env_append.each do |key, value|
          merged[key] = [ merged[key].presence, value ].compact.join(" ")
        end
      end
    end

    def prepare_dependency_status(result)
      return "timed out after #{Steps::Prepare::PER_COMMAND_TIMEOUT}s" if result.timed_out?
      return "operator killed" if result.operator_killed?
      return "stopped" if result.stopped?

      "exit #{result.exit_status || "unknown"}"
    end

    def run_with_span_recording(name:, runner_command:, display_command:, timeout_minutes:, span_recorder:, file:, sink:)
      silent_timeout = silent_timeout_for(timeout_minutes)
      ProcessRunner.new(
        env: env_with_stall_diagnostics(env, stall_diagnostic_plans(name:, command: display_command)),
        command: [ "bash", "-c", runner_command ],
        mounts: ProcessRunner.mounts(workspace.path),
        network: "grader",
        timeout: timeout_minutes.minutes,
        silent_timeout: silent_timeout,
        stall_diagnostic: ProcessRunner::StallDiagnostic.new(after: stall_diagnostic_after(silent_timeout)),
        kind: "grader",
        run: run,
        workflow: workflow,
        display_command: display_command,
        on_spawned_process: ->(process) { span_recorder.spawned_process = process },
        on_output_chunk: ->(chunk) do
          visible_chunk = span_recorder.consume(chunk)
          next if visible_chunk.empty?

          file.write(visible_chunk)
          file.flush
          sink.call(visible_chunk, kind: "grade_log")
        end
      ).run
    rescue StandardError
      span_recorder.finalize!(exit_code: nil, timed_out: false)
      raise
    end

    # Non-fatal side-effect detector — grader pass/fail is completely
    # untouched by this. A grader command is meant to validate, not mutate;
    # when one leaves uncommitted changes it usually means either the
    # generated output should be gitignored, or the command belongs in
    # .syrus.yml's formatters:/generated: section instead of grade:. See
    # config/syrus_docs/workflow_warnings.md.
    def capture_git_status(name:)
      # The host sees only inputs and outputs of a user-namespace overlay, not
      # the tracked tree, so there is nothing to compare.
      return nil if workspace.respond_to?(:namespace_overlay?) && workspace.namespace_overlay?

      GitRunner.new(env: GIT_READ_ONLY_ENV, workflow: workflow)
        .run("status", "--porcelain", chdir: workspace.path.to_s)
    rescue StandardError => e
      log("[grader:#{name}] warning: git status check failed (skipping side-effect detection): #{e.class}: #{e.message}")
      nil
    end

    # A grader command validates a checkout; it has no business writing the
    # repository metadata inside it. That is not merely untidy: the prepared
    # tree a checkout is materialized from is shared across the graders on a
    # host, and sharing `.git` through a hard link or an overlay lower is only
    # safe while nothing writes it. So the invariant is worth knowing about
    # before anything depends on it.
    #
    # Detection rather than refusal, deliberately: a grader that writes `.git`
    # is a repository-configuration problem, and failing a landing grader over
    # it would convert that into a stalled queue. The warning names the grader
    # so the configuration can be fixed; GIT_READ_ONLY_ENV below removes the
    # accidental cause in the meantime.
    def capture_git_metadata_digest
      return nil if workspace.respond_to?(:namespace_overlay?) && workspace.namespace_overlay?

      git_dir = workspace.path.join(".git")
      return nil unless git_dir.directory?

      entries = GIT_METADATA_PATHS.filter_map do |relative|
        path = git_dir.join(relative)
        next unless path.exist?

        [ relative, path.directory? ? directory_signature(path) : Digest::SHA256.file(path).hexdigest ]
      end
      entries.to_h
    rescue StandardError => e
      log("[grader] warning: git metadata digest failed (skipping immutability check): #{e.class}: #{e.message}")
      nil
    end

    def directory_signature(path)
      Digest::SHA256.hexdigest(
        Dir.glob(path.join("**", "*").to_s, File::FNM_DOTMATCH)
          .sort
          .map { |entry| "#{entry}:#{File.size(entry) rescue nil}" }
          .join("\n")
      )
    end

    def record_git_metadata_mutation_warning!(name:, command:, before:, after:)
      return if before.nil? || after.nil?
      return if before == after

      mutated = (before.keys | after.keys).select { |key| before[key] != after[key] }
      return if mutated.empty?

      log("[grader:#{name}] warning: grader wrote git metadata (#{mutated.join(', ')})")
      WorkflowWarnings.record!(
        workflow: workflow,
        step: step,
        kind: "grader_mutated_git_metadata",
        severity: "medium",
        title: "Grader #{name.inspect} wrote repository metadata",
        evidence: { "grader_name" => name, "command" => command, "mutated_paths" => mutated },
        suggested_prompt: "Grader #{name.inspect} (`#{command}`) changed #{mutated.join(', ')} inside .git while it ran. " \
          "A grader is meant to validate the checkout, not write to its repository: find the command or spec that " \
          "writes git metadata and make it operate on a scratch repository instead."
      )
    rescue StandardError => e
      log("[grader:#{name}] warning: failed to record git metadata warning: #{e.class}: #{e.message}")
    end

    def record_grader_side_effect_warning!(name:, command:, before_status:, after_status:)
      return if before_status.nil? || after_status.nil?
      return if before_status == after_status

      changed_files = git_status_diff_paths(before_status, after_status)
      return if changed_files.empty?

      WorkflowWarnings.record!(
        workflow: workflow,
        step: step,
        kind: "grader_side_effect",
        severity: "medium",
        title: "Grader #{name.inspect} produced uncommitted changes",
        evidence: { "grader_name" => name, "command" => command, "changed_files" => changed_files },
        suggested_prompt: grader_side_effect_prompt(name: name, command: command, changed_files: changed_files)
      )
    rescue StandardError => e
      log("[grader:#{name}] warning: failed to record grader side-effect warning: #{e.class}: #{e.message}")
    end

    # WorkflowWorkspace#setup registers ".syrus/" in .git/info/exclude, so in
    # a normally-set-up workspace `git status --porcelain` already omits our
    # own .syrus/grade-output/... log files. Filtering them here too is
    # belt-and-suspenders — Syrus's own bookkeeping writes are never a
    # "grader mutated the codebase" finding, exclude entry or not.
    def git_status_diff_paths(before_status, after_status)
      before_lines = before_status.to_s.each_line.map(&:chomp).to_set
      after_lines = after_status.to_s.each_line.map(&:chomp).to_set
      changed_lines = (before_lines - after_lines) | (after_lines - before_lines)
      changed_lines.filter_map { |line| git_status_line_path(line) }.reject { |path| path.start_with?(".syrus/") }.uniq
    end

    def git_status_line_path(line)
      return if line.blank?

      path = line[3..].to_s.strip
      path.include?(" -> ") ? path.split(" -> ").last.strip : path
    end

    def grader_side_effect_prompt(name:, command:, changed_files:)
      <<~PROMPT.strip
        Grader `#{name}` (`#{command}`) produced uncommitted changes to the workspace when it ran on this Job (files: `#{changed_files.join(', ')}`). Run this grader locally and reproduce the output. Determine whether the generated/modified files should be gitignored — if so, add them to `.gitignore` and stop. If not, root-cause why the grader produces this output. If the output is genuinely important and should be committed, consider moving this grader's command from `grade:` to `.syrus.yml`'s `formatters:` or `generated:` section instead, so it runs as an explicit deterministic pass rather than a validation step. Otherwise, use your judgment to fix the grader (or its command/config) so it does not mutate the codebase when run as a grader in this project.
      PROMPT
    end

    def record_formatter_like_grader_failure_warning!(name:, command:, exit_code:, timed_out:)
      return unless formatter_like_grader?(name: name, command: command)

      WorkflowWarnings.record!(
        workflow: workflow,
        step: step,
        kind: "formatter_like_grader_failure",
        severity: timed_out ? "high" : "medium",
        title: "Formatter-like grader #{name.inspect} failed",
        evidence: {
          "grader_name" => name,
          "command" => command,
          "exit_code" => exit_code,
          "timed_out" => timed_out,
          "suggested_section" => "formatters"
        },
        suggested_prompt: formatter_like_grader_failure_prompt(name: name, command: command, timed_out: timed_out)
      )
    rescue StandardError => e
      log("[grader:#{name}] warning: failed to record formatter-like grader warning: #{e.class}: #{e.message}")
    end

    def formatter_like_grader?(name:, command:)
      words = command_words(command)
      loop do
        launcher = FORMATTER_LAUNCHERS.find { |prefix| words.first(prefix.size) == prefix }
        break unless launcher

        words = words.drop(launcher.size)
      end
      executable = File.basename(words.first.to_s)
      return true if FORMATTER_EXECUTABLES.include?(executable)

      FORMATTER_SUBCOMMANDS[executable] == words[1]
    end

    # First words of the command, with leading VAR=value assignments dropped.
    def command_words(command)
      words = Shellwords.split(command.to_s)
      words.shift while words.first.to_s.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/)
      words
    rescue ArgumentError
      []
    end

    def formatter_like_grader_failure_prompt(name:, command:, timed_out:)
      timeout_note = timed_out ? " It timed out, so also check whether the command is being run too broadly and can be scoped to changed files." : ""
      <<~PROMPT.strip
        Grader `#{name}` (`#{command}`) looks like a deterministic formatter or style checker, but it failed while running as a required grader. Reproduce the command locally and decide whether this should remain a check-only grader or move to `.syrus.yml`'s `formatters:` section so Syrus can apply the deterministic change before graders run.#{timeout_note} If it must remain a grader, tighten the command/config so it is fast and reliable when run by Syrus.
      PROMPT
    end

    def grader_log_path(name)
      safe_name = GraderLogArchive.sanitize_name(name)
      Pathname.new(".syrus/grade-output/iteration-#{run.iteration}/#{safe_name}.log")
    end

    def open_grade_log(path, relative_path)
      flags = File::WRONLY | File::CREAT | File::TRUNC | nofollow_flag
      [ open_workspace_grade_log(relative_path, flags, 0o600, create_directories: true), nil ]
    rescue SystemCallError, IOError => e
      warning = grade_log_warning(relative_path, diagnostic_status(e, path))
      log("[grader diagnostic warning] #{warning.to_json}", kind: "system")
      [ File.open(File::NULL, "wb"), warning ]
    end

    def append_grade_diagnostic(path, relative_path, text)
      open_workspace_grade_log(relative_path, File::WRONLY | File::APPEND | nofollow_flag) { |file| file.write(text) }
      log(text, kind: "grade_log")
      nil
    rescue SystemCallError, IOError => e
      warning = grade_log_warning(relative_path, diagnostic_status(e, path))
      log("[grader diagnostic warning] #{warning.to_json}", kind: "system")
      log(text, kind: "grade_log")
      warning
    end

    def run_grader_augmentors!(name:, command:)
      context = Syrus::Plugin::Context::GraderContext.new(name:, command:, workspace_path: workspace.path)
      Syrus::Plugin::Dispatch.call(:ecosystem, :grader_diagnostics, context)
        .each { |line| log(line, kind: "grade_log") }
    end

    def capture_grade_log(path, relative_path, diagnostic_warning: nil, fallback_output: nil)
      warning = diagnostic_warning
      file = open_workspace_grade_log(relative_path, File::RDONLY | nofollow_flag)
      stat = file.stat
      unless stat.file?
        warning ||= grade_log_warning(relative_path, "not_regular_file")
        return { output: durable_grade_log_excerpt(fallback_output), bytes: 0, warning: warning }
      end

      bytes = stat.size
      if bytes > DIAGNOSTIC_CAPTURE_MAX_BYTES
        warning ||= grade_log_warning(relative_path, "oversized", "capture_limit_bytes" => DIAGNOSTIC_CAPTURE_MAX_BYTES)
        file.seek(-DIAGNOSTIC_CAPTURE_MAX_BYTES, IO::SEEK_END)
      end
      output = file.read(DIAGNOSTIC_CAPTURE_MAX_BYTES).to_s
      { output: grader_output_excerpt(output), bytes: bytes, warning: warning }
    rescue Errno::ENOENT
      warning ||= grade_log_warning(relative_path, "missing")
      { output: durable_grade_log_excerpt(fallback_output), bytes: 0, warning: warning }
    rescue SystemCallError, IOError => e
      warning ||= grade_log_warning(relative_path, diagnostic_status(e, path))
      { output: durable_grade_log_excerpt(fallback_output), bytes: 0, warning: warning }
    ensure
      file&.close
    end

    # Opens a log relative to an already-open workspace directory. Each
    # directory component is opened with O_NOFOLLOW and retained until the
    # leaf is open, so replacing an ancestor pathname cannot redirect an
    # operation outside the workspace between validation and use.
    def open_workspace_grade_log(relative_path, flags, mode = nil, create_directories: false, &block)
      raise Errno::ENOTSUP unless File.const_defined?(:NOFOLLOW)

      components = Pathname.new(relative_path.to_s).each_filename.to_a
      raise Errno::ELOOP if components.empty? || components.any? { |component| component == ".." }

      unless File.directory?("/proc/self/fd")
        return open_workspace_grade_log_by_path(components, flags, mode, create_directories: create_directories, &block)
      end

      directories = [ open_grade_log_directory(workspace.path) ]
      components[0...-1].each do |component|
        parent = directories.last
        child_path = "/proc/self/fd/#{parent.fileno}/#{component}"
        begin
          directories << open_grade_log_directory(child_path)
        rescue Errno::ENOENT
          raise unless create_directories

          Dir.mkdir(child_path, 0o700)
          directories << open_grade_log_directory(child_path)
        rescue Errno::ENOTDIR
          raise Errno::ELOOP
        end
      end

      leaf_path = "/proc/self/fd/#{directories.last.fileno}/#{components.last}"
      opener = ->(&block) do
        mode ? File.open(leaf_path, flags, mode, &block) : File.open(leaf_path, flags, &block)
      end
      return opener.call unless block_given?

      opener.call { |file| yield file }
    ensure
      directories&.reverse_each(&:close)
    end

    # Hosts without /proc/self/fd (macOS workers) cannot walk the log path
    # through directory descriptors. Refuse every ancestor that is not a real
    # directory, open the leaf without following a symlink, and then confirm
    # that the opened file is the one inside the workspace -- an ancestor
    # swapped for a symlink between the walk and the open resolves elsewhere.
    # Falling back to /dev/null instead silently dropped every grader log on
    # those hosts.
    def open_workspace_grade_log_by_path(components, flags, mode, create_directories:)
      root = workspace.path
      open_grade_log_directory(root).close
      current = Pathname.new(root)
      components[0...-1].each do |component|
        current = current.join(component)
        stat = begin
          File.lstat(current)
        rescue Errno::ENOENT
          raise unless create_directories

          Dir.mkdir(current, 0o700)
          File.lstat(current)
        end
        raise Errno::ELOOP unless stat.directory?
      end

      leaf = current.join(components.last)
      file = mode ? File.open(leaf, flags, mode) : File.open(leaf, flags)
      begin
        expected_parent = File.join(File.realpath(root), *components[0...-1])
        leaf_stat = File.lstat(leaf)
        unless File.realpath(current) == expected_parent && !leaf_stat.symlink? &&
            [ leaf_stat.dev, leaf_stat.ino ] == [ file.stat.dev, file.stat.ino ]
          raise Errno::ELOOP
        end
      rescue StandardError
        file.close
        raise
      end
      return file unless block_given?

      begin
        yield file
      ensure
        file.close
      end
    end

    def open_grade_log_directory(path)
      directory = File.open(path, File::RDONLY | nofollow_flag)
      return directory if directory.stat.directory?

      directory.close
      raise Errno::ELOOP
    rescue Errno::ENOTDIR
      raise Errno::ELOOP
    end

    # The log is read back as raw bytes; decode before excerpting so a
    # multibyte character survives instead of becoming "???".
    def grader_output_excerpt(output)
      output = ProcessOutput.utf8(output)
      output = failure_focused_output_excerpt(output) if output.bytesize > OUTPUT_INLINE_BYTES
      output
    end

    def durable_grade_log_excerpt(fallback_output = nil)
      output = JobLog.where(run_id: run.id, kind: "grade_log").order(:sequence, :id).pluck(:chunk).compact.join
      output = fallback_output.to_s if output.blank?
      start = [ output.bytesize - DIAGNOSTIC_CAPTURE_MAX_BYTES, 0 ].max
      grader_output_excerpt(output.safe_byteslice(start, DIAGNOSTIC_CAPTURE_MAX_BYTES).to_s)
    end

    def grade_log_warning(relative_path, status, extra = {})
      {
        "code" => "grader_diagnostic_artifact_unavailable",
        "artifact_type" => "grader_log",
        "path" => relative_path.to_s,
        "status" => status
      }.merge(extra)
    end

    def diagnostic_status(error, path)
      return "missing" if error.is_a?(Errno::ENOENT)
      return "unsafe_symlink" if error.is_a?(Errno::ELOOP) || path.symlink?
      return "unreadable" if error.is_a?(Errno::EACCES) || error.is_a?(Errno::EPERM)

      "unavailable"
    rescue SystemCallError
      "unavailable"
    end

    def nofollow_flag
      File.const_defined?(:NOFOLLOW) ? File::NOFOLLOW : 0
    end

    def failure_focused_output_excerpt(output)
      lines = output.lines
      matching_indexes = failure_context_indexes(lines)
      return output.safe_byteslice(-OUTPUT_INLINE_BYTES, OUTPUT_INLINE_BYTES) if matching_indexes.empty?

      sections = []
      sections << "Output is #{output.bytesize} bytes; showing failure-focused excerpts. The full log may live in the grader checkout, so re-run the command if this is not enough.\n"
      sections << excerpt_section("Log head", output.safe_byteslice(0, 2.kilobytes))
      selected_failure_indexes(matching_indexes).each_with_index do |line_index, snippet_index|
        first = [ line_index - OUTPUT_CONTEXT_BEFORE_LINES, 0 ].max
        last = [ line_index + OUTPUT_CONTEXT_AFTER_LINES, lines.length - 1 ].min
        sections << excerpt_section("Failure context #{snippet_index + 1} around line #{line_index + 1}", lines[first..last].join)
      end
      sections << excerpt_section("Log tail", output.safe_byteslice(-4.kilobytes, 4.kilobytes))

      excerpt = sections.compact.join("\n")
      excerpt.bytesize > OUTPUT_FAILURE_FOCUSED_BYTES ? excerpt.safe_byteslice(0, OUTPUT_FAILURE_FOCUSED_BYTES) : excerpt
    end

    def failure_context_indexes(lines)
      indexes = []
      lines.each_with_index do |line, index|
        next unless line.match?(FAILURE_OUTPUT_PATTERN)
        next if simulator_success_line?(line)
        next if line.match?(BENIGN_OUTPUT_PATTERN)

        indexes << index
      end
      indexes
    end

    # Which matches become excerpts. Taking the earliest left the budget at
    # the mercy of whatever a tool happens to print first, which for a
    # multi-worker test run is thousands of lines of progress output before
    # any failure. Keep both ends: the first couple, where a cascading root
    # cause (a failed require, a compile error) appears, and the last few,
    # where a run states its conclusions.
    def selected_failure_indexes(indexes)
      return indexes if indexes.size <= OUTPUT_FAILURE_SNIPPET_LIMIT

      head = indexes.first(OUTPUT_FAILURE_HEAD_SNIPPETS)
      tail = indexes.last(OUTPUT_FAILURE_SNIPPET_LIMIT - OUTPUT_FAILURE_HEAD_SNIPPETS)
      (head + tail).uniq.sort
    end

    def simulator_success_line?(line)
      line.include?(": success after") || line.include?("(expected success")
    end

    def excerpt_section(title, text)
      return nil if text.blank?

      "== #{title} ==\n#{text}"
    end

    # Announces that a grader produced test output. Core does not parse or
    # store it: which parser applies and what a test case even is belong to
    # whichever plugin owns test results.
    #
    # Inline delivery, because the path is inside the workflow workspace and
    # that is torn down when the workflow reaches a terminal state.
    def announce_test_output!(grader_name, output_path_str)
      absolute_path = workspace.path.join(output_path_str)
      unless absolute_path.exist?
        log("[grader:#{grader_name}] junit_output #{output_path_str.inspect} not found - skipping ingestion")
        return
      end

      Syrus::Events.publish(
        "step.grader.completed",
        run_id: run.id,
        workflow_id: run.step&.workflow_id,
        repository_id: run.job&.repository_id,
        grader_name: grader_name,
        junit_output_path: absolute_path.to_s,
        format_hint: output_path_str.to_s.split(".").last,
        workspace_path: workspace.path.to_s
      )
    end

    def env
      extra_env = Prepare.prep_extra_env(scope: PrepareScope.for_workflow(workflow), workspace_path: workspace.path)
      ProcessRunner.forwarded_env(
        Prepare.prep_env_forward,
        extra: workspace_dependency_env
          .merge(extra_env)
          .merge(resource_grant_env)
          .merge(previous_failure_env)
          .merge(base_ref_env)
          .merge(GIT_READ_ONLY_ENV)
      )
    end

    # The base this workflow diffs against, for graders that select work from
    # changed files. Without it a selector has to guess from the checkout's
    # refs, and an immutable source checkout has neither a branch nor
    # origin/main -- its origin/HEAD names the workflow's own branch -- so a
    # stacked Job's guess fails and the focused grader runs the full suite.
    def base_ref_env
      base_ref = WorkflowWorkspace.base_ref_for(job, workflow: workflow)
      base_ref.present? ? { "SYRUS_BASE_REF" => base_ref } : {}
    rescue StandardError => e
      Rails.logger.warn("[Grader] base ref unavailable for Step ##{step.id}: #{e.class}: #{e.message}")
      {}
    end

    # The grant is the sole allocator for this grader: the parallelism it sizes
    # itself with and the ceiling it runs under come from one resolution, not
    # two independent ones. It travels as environment, never baked into the
    # command -- the command text is fingerprinted, so a host-dependent `-n 8`
    # would make a green grade uncarryable across workers of different sizes.
    def resource_grant_env
      grant = GraderResourceGrant.for(run: run)
      log("[grader:#{step.details&.dig('name')}] resource grant: #{grant.cpu_cores} cpu of " \
          "#{grant.details['host_capacity']} on this host " \
          "(requested #{grant.details['requested_cpu']}; " \
          "#{grant.details['fixed_claims']} already claimed, " \
          "#{grant.details['unbounded_claimants']} peer(s) sharing the remainder)")
      {
        "SYRUS_PROCESS_PARALLELISM" => grant.cpu_cores.to_s
      }.merge(grant.memory_max_bytes ? { "SYRUS_MEMORY_LIMIT_BYTES" => grant.memory_max_bytes.to_s } : {})
    rescue StandardError => e
      Rails.logger.warn("[Grader] resource grant failed for Step ##{step.id}: #{e.class}: #{e.message}")
      { "SYRUS_PROCESS_PARALLELISM" => RunProcessParallelism.for(run: run).to_s }
    end

    # Spec files that failed this same grader on the previous loop iteration.
    # A grader command may use these to check the known-bad set first and bail
    # out before the full suite: a repair that did not work is then rejected in
    # seconds instead of after a full run. This is a fail-fast gate only --
    # passing it proves nothing, so the full suite still runs behind it and
    # still decides the verdict.
    def previous_failure_env
      paths = PreviousGraderFailures.spec_paths_for(step)
      return {} if paths.empty?

      { "SYRUS_PREVIOUS_FAILED_SPECS" => paths.join(" ") }
    rescue StandardError => e
      Rails.logger.warn("[Grader] previous failure lookup failed for Step ##{step.id}: #{e.class}: #{e.message}")
      {}
    end
  end
end
