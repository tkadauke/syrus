require "open3"

module Steps
  # Base class for all v1 step handlers. A handler is a PORO that
  # takes a Run, does the work for one Step's one attempt, and
  # returns. Handlers do *not* manage Run/Step state transitions —
  # the orchestrator (RunJob's dispatch) wraps the call and
  # transitions on success / fail.
  #
  # Two flavors:
  #
  # - **Agentic handlers** (Implement, Summarize, Respond,
  #   SummarizeAmend, AnalyzeAndFix, AgentRebase, Manual) spawn
  #   the Workflow's configured agent provider. They share the helpers
  #   in this base class for prompt resolution, generic session capture,
  #   and cross-step session continuation.
  #
  # - **Non-agentic handlers** (PrOpen, Push, AutoRebase,
  #   ForcePush) just run service code (PullRequestOpener,
  #   `git push`, AutoRebase service). They use the same
  #   workspace and #log API as agentic handlers but don't touch
  #   any of the agent/MCP/session machinery.
  #
  # Handlers raise StepFailed on irrecoverable failure. The
  # orchestrator catches it, transitions the Run + Step to
  # failed, and increments the Workflow's failure_count.
  class Base
    include PushProtectionRecovery

    # Pure data describing how a failed handler can be recovered. Consumers
    # deliberately do not live here: declarations are the shared vocabulary
    # that the recovery planner and presentation layers will consume.
    Declaration = Data.define(:code, :with, :automatic, :session, :target, :guidance, :copy) do
      def initialize(code:, with:, automatic:, session:, target:, guidance:, copy: nil)
        super(
          code: code.to_s.freeze,
          with: with.to_sym,
          automatic: !!automatic,
          session: session.to_sym,
          target: target.to_sym,
          guidance: guidance.to_sym,
          copy: Steps::Base::RecoveryDeclarations.deep_freeze(copy)
        )
        freeze
      end

      def in_place? = automatic && with.in?(%i[retry_step rerun_iteration defer])
    end

    Undeclared = Data.define
    UNDECLARED = Undeclared.new.freeze
    UNDECLARED_RECOVERY = UNDECLARED

    module RecoveryDeclarations
      ACTIONS = Problem::Kind::REMEDIATIONS
      SESSIONS = %i[resume fresh].freeze
      TARGETS = %i[self loop_start branch_head iteration].freeze
      GUIDANCE = %i[required optional none].freeze
      USES = %i[git github_api prepare].freeze

      ScopeRule = Data.define(:scope, :retryable, :attributes) do
        def initialize(scope:, retryable:, attributes:)
          super(scope: scope.to_sym, retryable: !!retryable, attributes: attributes.freeze)
          freeze
        end
      end

      module FamilyInclusion
        def append_features(base)
          super
          base.__send__(:register_recovery_family, self) if base.respond_to?(:register_recovery_family, true)
        end
      end

      def self.extended(receiver)
        receiver.singleton_class.prepend(FamilyInclusion) if receiver.is_a?(Module) && !receiver.is_a?(Class)
      end

      def self.deep_freeze(value)
        case value
        when Hash
          value.each { |key, item| deep_freeze(key); deep_freeze(item) }
        when Array
          value.each { |item| deep_freeze(item) }
        when String, Symbol, Numeric, TrueClass, FalseClass, NilClass
          # JSON-like values and symbol keys are the complete copy vocabulary.
        else
          raise ArgumentError, "recovery copy must contain only pure data"
        end
        value.freeze
      end

      def recovery_family
        raise ArgumentError, "recovery_family is only valid on modules" unless is_a?(Module) && !is_a?(Class)

        @recovery_family = true
        self
      end

      def recovery_family? = !!@recovery_family

      def recovers(code, with:, automatic:, session:, target:, guidance:, copy: nil)
        problem = Problem::Kind.resolve(code)
        raise ArgumentError, "unknown recovery problem code=#{code.inspect}" unless problem
        validate_automatic!(automatic)

        declaration = Declaration.new(
          code: problem.code, with: validate_recovery_value!(:action, with, ACTIONS), automatic: automatic,
          session: validate_recovery_value!(:session, session, SESSIONS),
          target: validate_recovery_value!(:target, target, TARGETS),
          guidance: validate_recovery_value!(:guidance, guidance, GUIDANCE), copy: copy
        )
        own_recovery_declarations[problem.code] = declaration
      end

      def recovers_scope(scope, retryable:, with:, automatic: retryable,
                         session: default_recovery_session(with), target: :self,
                         guidance: :none, copy: nil)
        unless self == Steps::Base || recovery_family?
          raise ArgumentError, "recovers_scope is only valid on Steps::Base and recovery family modules"
        end
        raise ArgumentError, "unknown problem scope=#{scope.inspect}" unless Problem::Kind::SCOPES.include?(scope.to_sym)
        validate_automatic!(automatic)

        attributes = {
          with: validate_recovery_value!(:action, with, ACTIONS), automatic: automatic,
          session: validate_recovery_value!(:session, session, SESSIONS),
          target: validate_recovery_value!(:target, target, TARGETS),
          guidance: validate_recovery_value!(:guidance, guidance, GUIDANCE),
          copy: RecoveryDeclarations.deep_freeze(copy)
        }.freeze
        own_recovery_scope_rules << ScopeRule.new(scope: scope, retryable: retryable, attributes: attributes)
      end

      def recovery_uses(*uses)
        return inherited_recovery_uses if uses.empty?

        unknown = uses.map(&:to_sym) - USES
        raise ArgumentError, "unknown recovery capability=#{unknown.first.inspect}" if unknown.any?

        @recovery_uses = (own_recovery_uses + uses.map(&:to_sym)).uniq.freeze
      end

      def recovery_for(code)
        problem = Problem::Kind.resolve(code)
        return UNDECLARED unless problem

        recovery_sources.each do |source|
          declaration = source.__send__(:own_recovery_declarations)[problem.code]
          return declaration if declaration

          rule = source.__send__(:own_recovery_scope_rules).reverse.find do |candidate|
            candidate.scope == problem.scope && candidate.retryable == problem.retryable
          end
          return Declaration.new(code: problem.code, **rule.attributes) if rule
        end
        UNDECLARED
      end

      private

      def register_recovery_family(family)
        raise ArgumentError, "#{family} is not a recovery family" unless family.recovery_family?

        @recovery_families = (Array(@recovery_families) + [ family ]).uniq.freeze
      end

      def recovery_sources
        sources = [ self ] + Array(@recovery_families).reverse
        sources + (is_a?(Class) && superclass.respond_to?(:recovery_sources, true) ? superclass.__send__(:recovery_sources) : [])
      end

      def own_recovery_declarations = (@recovery_declarations ||= {})
      def own_recovery_scope_rules = (@recovery_scope_rules ||= [])
      def own_recovery_uses = (@recovery_uses ||= [].freeze)

      def inherited_recovery_uses
        sources = recovery_sources
        sources.flat_map { |source| source.__send__(:own_recovery_uses) }.uniq.freeze
      end

      def default_recovery_session(action) = action.to_sym == :resume_step ? :resume : :fresh

      def validate_recovery_value!(name, value, allowed)
        normalized = value.to_sym
        return normalized if allowed.include?(normalized)

        raise ArgumentError, "unknown recovery #{name}=#{value.inspect}"
      end

      def validate_automatic!(value)
        return value if value == true || value == false

        raise ArgumentError, "recovery automatic must be true or false"
      end
    end

    extend RecoveryDeclarations

    Problem::Kind.entries.select { |problem| %i[any_run agentic].include?(problem.origin) }.each do |problem|
      recovers(
        problem.code,
        with: problem.default_remediation,
        automatic: problem.retryable,
        session: problem.default_remediation == :resume_step ? :resume : :fresh,
        target: :self,
        guidance: :none
      )
    end

    # Shared handler helpers can emit these even when a concrete handler does
    # not otherwise advertise the whole git or GitHub capability family.
    recovers :git_state_corrupt, with: :restart_workflow, automatic: false,
             session: :fresh, target: :self, guidance: :none
    recovers :github_push_protection, with: :escalate, automatic: false,
             session: :fresh, target: :self, guidance: :none

    class << self
      # Recovery families override this to resolve a declaration's symbolic
      # target without teaching callers the concrete kinds in that family.
      def recovery_target_for(step, target:)
        step
      end

      def recovery_loop_role = nil
      def recovery_loop_family = nil
      def recovery_publication_role = nil

      # Step handlers opt into implementation-question observability through
      # this polymorphic hook. Generic MCP tooling never dispatches on kind.
      def record_operator_question(run:, resolution:, question_count:)
      end
    end
    # A step failure, optionally carrying the Problem it represents.
    #
    # Historically a step raised prose and every downstream layer regex-matched
    # its way back to a meaning the step already knew --- the classifier, the
    # landing-failure handler and the merge-train handler each kept their own
    # copy of that guess, and they disagreed. A step that knows what went wrong
    # says so here instead, in the shared vocabulary (Problem::Kind), and the
    # layers read it.
    #
    # Emission is optional on purpose. Most failures are genuinely opaque at
    # the raise site (a git command failed, the provider returned something
    # unexpected) and are still classified downstream from evidence; this is
    # for the cases where guessing is silly because the step was certain.
    class StepFailed < StandardError
      # Declares the Problem code a whole exception class always represents,
      # so every `raise BranchDiverged, "..."` site carries it for free.
      # Inherited, so a subclass narrows its parent rather than restating it.
      def self.problem_code(code = nil)
        return @problem_code = code.to_s if code

        @problem_code || (superclass.respond_to?(:problem_code) ? superclass.problem_code : nil)
      end

      attr_reader :evidence

      def initialize(message = nil, problem_code: nil, evidence: {})
        super(message)
        @explicit_problem_code = problem_code&.to_s
        @evidence = evidence.to_h
      end

      # The Problem this failure represents, or nil when the step did not
      # claim to know. Unmapped codes resolve to nil rather than raising: this
      # runs on the failure path, where a new exception turns a handled
      # failure into a crash.
      #
      # A step that did not declare a code but raised this while handling a
      # GitRunner::GitError or an Octokit error -- `rescue GitError => e;
      # raise StepFailed, "...: #{e.message}"` is the common shape -- still
      # declares what that underlying failure was (FailureProblems), so a
      # dropped connection is retryable and a missing ref is not without the
      # classifier reading the wrapped message back.
      def problem
        code = @explicit_problem_code || self.class.problem_code
        return FailureProblems.for_exception(cause) if code.blank?

        Problem.resolve(code, evidence: evidence)
      end
    end

    class NoChangesProduced < StepFailed; end
    class CannotProceed < StandardError
      attr_reader :reason

      def initialize(reason)
        @reason = reason.to_s
        super(@reason.presence || "agent reported it cannot proceed")
      end
    end
    class StepSkipped < StandardError
      attr_reader :reason

      def initialize(message = nil, reason:)
        @reason = reason.to_s
        super(message)
      end
    end
    class AgentGaveUpWaiting < StepFailed
      problem_code :agent_gave_up_waiting
    end
    class AgentTimedOut < StepFailed
      problem_code :timeout
    end

    class AuthorizationCheckpointReached < StandardError; end
    class AwaitingOperatorAnswer < StandardError; end

    # Raised when the Run was ended from outside -- a reaper, a workspace
    # repair or an operator stop -- while this handler was still preparing.
    # It is not a failure of the step: the Run already holds its terminal
    # state, and RunJob stops without writing another one.
    class RunEndedExternally < StandardError; end
    AGENT_RESULT_PROBLEM_CODES = {
      "error_during_execution" => "provider_transient",
      "error_max_turns" => "agent_max_turns",
      "mcp_sidecar_failed" => "mcp_sidecar_failure",
      "muse_rules_context_too_large" => "muse_rules_context_too_large",
      "process_failed" => "provider_transient",
      "process_start_failed" => "agent_start_failed",
      "server_error" => "provider_transient",
      "turn_failed" => "provider_transient",
      ProviderPromptTooLong::OUTCOME => "provider_prompt_too_long",
      ProviderResumeUnavailable::OUTCOME => "agent_resume_unavailable",
      ProviderAuthFailure::OUTCOME => "provider_auth_expired",
      ProviderContentRefusal::OUTCOME => "provider_content_refused",
      ProviderModelUnsupported::OUTCOME => "provider_model_unsupported",
      ProviderUsageLimit::OUTCOME => "provider_usage_limit",
      ProviderPolicyRefusal::OUTCOME => "provider_policy_refusal"
    }.freeze
    DISK_FULL_PATTERN =
      /\bENOSPC\b|No space left on device|Disk quota exceeded|database or disk is full|insufficient (?:disk|storage|space)|not enough (?:disk|storage|space)/i
    DEFAULT_AGENT_RESUME = Object.new.freeze
    DISABLE_AGENT_RESUME = "__syrus_disable_agent_resume__".freeze

    # Claude Code's built-in generic tools that read like a plausible
    # findings-reporting destination but are NOT the step-required MCP tool.
    # Reviewer steps (adversarial_review, visual_review) read as generic
    # code-review tasks, so the model can pattern-match to one of these
    # instead of the named submit_* MCP tool. Passed as
    # disallowed_tools so the CLI itself refuses to expose them.
    REVIEW_COLLIDING_TOOLS = %w[ReportFindings].freeze

    # Shared buffering thresholds — used by buffered_log_sink (agent
    # output) and by Prepare#stream_buffered (shell command output).
    LOG_FLUSH_BYTES    = 16 * 1024
    LOG_FLUSH_INTERVAL = 1.0
    LOG_FLUSH_MIN_GAP  = 0.2
    LOG_FLUSH_MAX_BUF  = 1.megabyte

    attr_reader :run, :step, :workflow, :job, :repository

    def initialize(run)
      @run = run
      @step = run.step
      @workflow = step.workflow
      @job = workflow.job
      @repository = job.repository
    end

    def call
      raise NotImplementedError, "#{self.class.name} must implement #call"
    end

    private

    def workspace
      @workspace ||= StepWorkspace.for(step, run: run, log: method(:log))
    end

    # True when a git push was rejected because the remote branch moved. The
    # answer is GitFailureDiagnosis's (recorded on GitError#kind): the remote
    # branch holds a commit the pushed HEAD does not descend from. Nothing
    # here reads git's or a server hook's output, so a `remote:` line that
    # happens to say "non-fast-forward" cannot misroute a transient failure,
    # and a changed git wording cannot hide a real divergence.
    def push_rejected?(error)
      error.respond_to?(:kind) && error.kind == :push_rejected
    end

    # `failure_code` is the string a Workflows::Try branch matches on, and it
    # stays exactly what it was. `problem_code` is the same event in the shared
    # vocabulary (Problem::Kind), recorded beside it so the reconciler and the
    # run classification can be checked against the branch that handled it.
    #
    # Deliberately not raising on an unmapped code: this runs on the failure
    # path, where a new exception would turn a handled failure into a crash.
    # spec/models/problem/kind_spec.rb pins the mapping statically instead.
    # Fails the step with an explicit Problem code, for handlers that know
    # exactly what went wrong. Prefer this over a bare `raise StepFailed` when
    # the answer is not a guess: the message stays for humans, and the code is
    # what the classifier, the landing handler and any adjudicator read.
    def fail_with!(code, message, evidence: {})
      raise StepFailed.new(message, problem_code: code, evidence: evidence)
    end

    # GitHub accepted this commit; it becomes the clean anchor for any later
    # push-protection repair on the same Job.
    def record_accepted_push!
      PushProtection::Ledger.for(workflow).record_accepted!(head_sha)
    rescue StandardError => e
      log("push protection: could not record accepted anchor: #{e.class}", kind: "system")
    end

    def mark_failure_code!(code)
      details = step.details.to_h.merge("failure_code" => code)
      problem = Problem::Kind.resolve(code)
      details["problem_code"] = problem.code if problem

      step.update!(details: details)
    end

    def workspace_dependency_env
      WorkspaceDependencyEnv.for(workspace.path)
    end

    def append_output_tail(tail, chunk, max_bytes:)
      ProcessOutput.append_tail(tail, chunk, max_bytes)
    end

    def compact_output_tail(tail)
      ProcessOutput.utf8(tail).strip
    end

    # Announces that a step just finished running a shell command, so
    # subscribers can snapshot whatever the command touched.
    #
    # Inline, and inline for a reason: a subscriber runs a tool against the
    # workspace, which is torn down when the workflow reaches a terminal state,
    # and needs the same scrubbed env the command itself had -- hence passing
    # the subclass's own `env` through. Never fails the step; observing a
    # command is not part of its success or failure.
    def publish_command_completed!(step_kind:, label:)
      Syrus::Events.publish(
        "step.command.completed",
        run_id: run.id,
        workflow_id: workflow.id,
        job_id: run.job_id,
        step_kind: step_kind,
        label: label,
        workspace_path: workspace.path.to_s,
        env: env
      )
    rescue StandardError => e
      log("[#{step.kind}] command-completed event failed: #{e.class}: #{e.message}", kind: "system")
    end

    # Tools a metadata-only agent turn (summarize, summarize_amend) never needs:
    # it describes a change through MCP tools and must not make one. Providers
    # that cannot restrict tools ignore the list; the workspace guard below
    # still holds them to it.
    METADATA_ONLY_DISALLOWED_TOOLS = %w[Bash Edit MultiEdit NotebookEdit Write].freeze

    METADATA_ONLY_RETRY_WARNING = <<~TEXT.strip
      IMPORTANT: your previous attempt at this step changed files or git history
      in the workspace. That is not allowed here, and the workspace has been
      restored. This step only describes the change: do not edit, create, delete,
      stage or commit anything, and do not run commands that write to the
      workspace. Call the required MCP tool and stop.
    TEXT

    # Runs a metadata-only agent turn and holds it to leaving the workspace as
    # it found it. The block runs the agent and is given text to append to its
    # prompt (empty on the first attempt). When the turn changed the workspace,
    # it is restored to the state captured before the turn and the turn runs
    # once more with METADATA_ONLY_RETRY_WARNING; a second change fails the
    # step. A workspace that was already dirty before the turn cannot be
    # restored without losing what was there, so a change then fails at once.
    def with_metadata_only_workspace_guard(context:)
      before = capture_workspace_git_state
      warning = ""
      2.times do |attempt|
        yield warning
        changed = workspace_git_state_change(before)
        return unless changed

        log("#{context}: metadata-only agent turn changed workspace git state (#{changed}); refusing to continue")
        if attempt.zero? && restorable_workspace_git_state?(before)
          restore_workspace_git_state!(before, context: context)
          warning = METADATA_ONLY_RETRY_WARNING
          next
        end

        raise StepFailed,
              "#{context} changed workspace contents or git history; metadata-only steps must only call MCP tools"
      end
    end

    def capture_workspace_git_state
      git = GitRunner.new
      {
        "head" => git.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip,
        "tree" => git.run("rev-parse", "HEAD^{tree}", chdir: workspace.path.to_s).strip,
        "status" => git.run("status", "--porcelain", chdir: workspace.path.to_s)
      }
    end

    # nil when the workspace is as `before` found it; otherwise what changed,
    # for the log.
    def workspace_git_state_change(before)
      after = capture_workspace_git_state
      return "HEAD #{before["head"]} -> #{after["head"]}" if after["head"] != before["head"]
      return "tree changed" if after["tree"] != before["tree"]
      return nil if after["status"].strip == before["status"].strip

      "status: #{after["status"].lines.map(&:strip).reject(&:empty?).first(10).join(", ")}"
    end

    def restorable_workspace_git_state?(before)
      before["status"].strip.empty? && before["head"].present?
    end

    # Back to the commit the turn started from, without what it added. Ignored
    # files (build products, dependencies) are left alone: they are invisible
    # to the guard, and `clean` without -x keeps them.
    def restore_workspace_git_state!(before, context:)
      log("#{context}: restoring the workspace to #{before["head"]} before retrying", kind: "system")
      git = GitRunner.new
      git.run("reset", "--hard", before["head"], chdir: workspace.path.to_s)
      git.run("clean", "-fd", chdir: workspace.path.to_s)
    end

    # Shared transcript-append + heartbeat-bump for this Run, used
    # by streamed agent output and by handler-emitted log lines.
    # Resilient to blank input — see RunJob#log for the same
    # contract; RecordInvalid on empty chunks would crash a step
    # mid-stream.
    def log(chunk, kind: nil, **metadata)
      text = chunk.to_s
      if text.strip.empty?
        RunHeartbeat.touch(run)
        return
      end
      JobLog.append!(run: run, chunk: text, kind: kind, **metadata)
      RunHeartbeat.touch(run)
    end

    def heartbeat!
      RunHeartbeat.touch(run, force: true)
    end

    def prompt_spill
      @prompt_spill ||= Prompts::Truncate::Spill.new(workspace_path: workspace.path, key: run.id)
    end

    # Keep the Run attributable while Ruby is blocked inside a long operation
    # that cannot emit incremental output (for example an Active Storage
    # upload). Without this, the reconciler can mistake live work for a dead
    # worker and start a second handler against the same Step.
    def with_run_heartbeat(interval: 15.seconds)
      RunHeartbeat.during(run, interval: interval) { yield }
    end

    def execution_terminalized?
      run.reload.terminal? || step.reload.terminal? || workflow.reload.terminal?
    end

    def continue_side_effects?(context)
      return true unless execution_terminalized?

      log(
        "#{context} skipped because execution is already terminal " \
        "(run=#{run.state}, step=#{step.state}, workflow=#{workflow.state})",
        kind: "system"
      )
      false
    end

    # Returns [sink, flush] — a buffering wrapper around #log. The sink
    # lambda accumulates chunks and flushes to one JobLog row when either
    # LOG_FLUSH_BYTES or LOG_FLUSH_INTERVAL elapses, but never more often
    # than LOG_FLUSH_MIN_GAP unless LOG_FLUSH_MAX_BUF is reached. Flush also
    # triggers on kind change so different-typed chunks stay in separate rows.
    # Caller must call flush.call after the stream ends to drain any
    # trailing partial buffer.
    def buffered_log_sink
      transcript_filter = ToolTranscriptFilter.new
      buffer     = +""
      last_kind  = nil
      last_flush = Time.current

      flush = lambda do
        next if buffer.empty?
        log(buffer.chomp, kind: last_kind)
        buffer.clear
        last_flush = Time.current
      end

      sink = lambda do |chunk, kind: nil, tool_name: nil, tool_input: nil,
                       tool_result_content: nil, tool_result_error: nil,
                       tool_use_id: nil, **|
        text = chunk.to_s
        next if text.strip.empty?  # mirrors #log: blank lines don't accumulate
        if transcript_filter.omit?(tool_name, tool_use_id)
          text = ToolPayloadRedactor::REDACTED
          tool_input = {} if tool_input
          tool_result_content = ToolPayloadRedactor::REDACTED if tool_result_content
        end
        record_mcp_tool_usage(kind: kind,
                              tool_name: tool_name,
                              tool_input: tool_input,
                              tool_result_content: tool_result_content,
                              tool_result_error: tool_result_error,
                              tool_use_id: tool_use_id)
        tool_metadata = {
          tool_name: tool_name,
          tool_input: tool_input,
          tool_result_content: tool_result_content,
          tool_result_error: tool_result_error,
          tool_use_id: tool_use_id
        }.compact
        if tool_metadata.present?
          flush.call
          log(text, kind: kind, **tool_metadata)
          next
        end
        flush.call if !buffer.empty? && kind != last_kind
        last_kind = kind
        buffer << text
        flush.call if log_flush_ready?(buffer, last_flush)
      end

      [ sink, flush ]
    end

    def log_flush_ready?(buffer, last_flush)
      elapsed = Time.current - last_flush
      flush_due = buffer.bytesize >= LOG_FLUSH_BYTES || elapsed >= LOG_FLUSH_INTERVAL
      rate_ok = elapsed >= LOG_FLUSH_MIN_GAP || buffer.bytesize >= LOG_FLUSH_MAX_BUF

      flush_due && rate_ok
    end

    def record_mcp_tool_usage(kind:, tool_name:, tool_input:, tool_result_content:, tool_result_error:, tool_use_id:)
      return unless kind.to_s.in?(%w[tool_call tool_result])
      return unless mcp_tool_name?(tool_name) || mcp_tool_result_id?(tool_use_id)

      if kind.to_s == "tool_call"
        McpToolUsageRecorder.record_workflow_tool_call(
          run: run,
          tool_name: tool_name,
          tool_use_id: tool_use_id,
          tool_input: tool_input
        )
      else
        McpToolUsageRecorder.record_workflow_tool_result(
          run: run,
          tool_name: tool_name,
          tool_use_id: tool_use_id,
          content: tool_result_content,
          error: tool_result_error == true
        )
      end
    rescue StandardError => e
      Rails.logger.warn("[McpToolUsageRecorder] workflow transcript usage record skipped: #{e.class}: #{e.message}")
    end

    def mcp_tool_name?(tool_name)
      name = tool_name.to_s
      name.start_with?("mcp__") || name.include?(".")
    end

    def mcp_tool_result_id?(tool_use_id)
      tool_use_id.present? && McpToolUsage.where(run: run, tool_use_id: tool_use_id.to_s).exists?
    end

    def utf8(text)
      ProcessOutput.utf8(text, replace: "")
    end

    # ---- Agentic helpers (used by agent-spawning handlers) ----

    # Drive the configured agent provider in this Workflow's workspace,
    # continuing from the upstream step's session when
    # one is available. Streams transcript chunks into JobLog,
    # captures the new session transcript on success, raises StepFailed
    # on any of the non-success outcomes.
    def run_agent(prompt:, max_turns: nil, resume_session_id: DEFAULT_AGENT_RESUME, required_mcp_tools: nil,
                  disallowed_tools: nil, enforce_required_mcp_tools: false, workload_policy: nil)
      ensure_run_still_active!("launching the agent")
      prompt = AgentEnvironmentSnapshot.new(run: run, workspace_path: workspace.path).apply_to(prompt)
      prompt = JobAttachmentContext.new(job: job, workspace_path: workspace.path).apply_to(prompt)
      if McpToolPolicy.for(McpToolContext.from_run(run)).include?(Mcp::Tools::AskOperatorQuestionTool)
        resolution = AgentQuestions::PolicyResolution.for(job)
        prompt = [ prompt, Prompts::AgentQuestionPolicy.new(resolution: resolution).to_s ].join("\n\n")
        record_question_policy_observability(resolution)
      end
      adapter = resume_session_id.equal?(DEFAULT_AGENT_RESUME) ? agent_adapter : agent_adapter_for(resume_session_id)
      max_turns = run.artifacts.to_h.dig("operator_retry", "max_turns") || max_turns
      sink, flush = buffered_log_sink
      begin
        result = adapter.run(
          prompt: prompt,
          log_sink: sink,
          max_turns: max_turns,
          required_mcp_tools: required_mcp_tools,
          disallowed_tools: disallowed_tools,
          model: model,
          effort_level: effort_level,
          workload_policy: workload_policy
        )
      ensure
        flush.call
      end

      if result.outcome == "error_max_turns"
        run.update!(artifacts: run.artifacts.to_h.merge("exhausted_turn_budget" => (max_turns || job.user.agent_max_turns)))
      end
      adapter.record_result!(result, log: ->(message) { log(message) })
      Runs::ReportedModel.record!(run, result.model) if result.respond_to?(:model)
      raise AwaitingOperatorAnswer if run.agent_questions.active.exists?
      raise AuthorizationCheckpointReached if authorization_checkpoint_waiting?
      missing_required_tools = log_mcp_required_tool_health(required_mcp_tools)
      capture_mcp_sidecar_stderr if result.outcome == "mcp_sidecar_failed" || required_mcp_tools.present?

      if ProviderPolicyRefusal.outcome?(result.outcome)
        fail_with!(
          :provider_policy_refusal,
          "provider refused the request under its policy",
          evidence: { provider: agent_provider, outcome: result.outcome, final_text: result.final_text.to_s.truncate(500) }.compact
        )
      end

      raise AgentTimedOut, "agent timed out"                         if result.timed_out
      raise agent_result_failure(result)                              if result.is_error
      unless result.success?
        fail_with!(:provider_transient, "agent exited #{result.exit_status}", evidence: { exit_status: result.exit_status })
      end
      raise CannotProceed, cannot_proceed_reason if cannot_proceed_reported?
      if enforce_required_mcp_tools && missing_required_tools.present?
        fail_for_missing_required_tools!(
          missing_required_tools,
          "required MCP tool(s) were not called: #{missing_required_tools.join(', ')}"
        )
      end

      result
    rescue AgentProviders::ConfigurationError => e
      fail_with!(:provider_auth_or_config, e.message, evidence: { provider: agent_provider })
    end

    def record_question_policy_observability(_resolution)
    end

    # Preparation can take minutes, and the Run may be ended from outside in
    # the meantime. Launching an agent for an ended Run cannot succeed -- its
    # invocation context is already closed -- and only buries the real
    # terminal state under a misleading agent failure. Call at long phase
    # boundaries; it raises RunEndedExternally when there is nothing to do.
    def ensure_run_still_active!(phase)
      # Fresh copies, so the handler's in-memory records (and anything it has
      # set but not yet saved) are left alone.
      [ run, step, workflow ].each do |record|
        fresh = record.class.find_by(id: record.id)
        label = "#{record.class.name.downcase} ##{record.id}"
        raise RunEndedExternally, "#{label} no longer exists; stopping before #{phase}" if fresh.nil?
        raise RunEndedExternally, "#{label} is #{fresh.state}; stopping before #{phase}" if fresh.terminal?
        ensure_still_owned!(fresh, label, phase) if record.is_a?(Run)
      end
    end

    # A worker that looked dead had its Run requeued, and possibly claimed by
    # another worker; if this process was only stalled, it must not carry on.
    # The Run is no longer running, or its execution_attempt moved past the
    # one this process claimed. Only for a Run this process actually claimed.
    def ensure_still_owned!(fresh, label, phase)
      claimed = run.claimed_execution_attempt
      return if claimed.nil?

      unless fresh.running?
        raise RunEndedExternally, "#{label} was requeued (#{fresh.state}); stopping before #{phase}"
      end
      return if fresh.execution_attempt.to_i == claimed

      raise RunEndedExternally,
        "#{label} was claimed again (attempt #{fresh.execution_attempt}, this executor holds #{claimed}); stopping before #{phase}"
    end

    def authorization_checkpoint_waiting?
      [ run, workflow, job ].uniq.any? { |origin| origin.reload.waiting_for_permission? }
    end

    def agent_result_failure(result)
      outcome = result.outcome.presence || "error"
      evidence = {
        outcome: outcome,
        provider: agent_provider,
        final_text: result.final_text.to_s.truncate(500).presence
      }.compact
      # Process failures may happen before a provider emits any structured
      # terminal event. In that case final_text is the only durable launcher
      # diagnostic. Other provider outcomes keep their established exception
      # copy while still exposing final_text through structured evidence.
      detail = result.final_text.to_s.truncate(500).presence if outcome == "process_failed"
      message = [ "agent reported #{outcome}", detail ].compact.join(": ")
      StepFailed.new(message,
                     problem_code: agent_result_problem_code(result),
                     evidence: evidence)
    end

    def agent_result_problem_code(result)
      # Structured facts recorded where Syrus observed them, never prose.
      return "run_invocation_ended" if McpInvocationContext.rejected_after_end?(run)
      declared = AGENT_RESULT_PROBLEM_CODES[result.outcome.to_s]
      # A specific declared outcome (auth, refusal, usage limit...) is the real
      # cause; the undelivered prompt only explains a generic failure.
      generic = declared.nil? || declared == "provider_transient"
      return "stdin_race_failed" if generic && run.spawned_processes.where(kind: "agent", outcome: "stdin_not_consumed").exists?
      # The agent failed without ever opening a session, seeing a tool or
      # calling one, while this step required the Syrus MCP server: it never
      # came up. A provider that gives up on a slow-booting sidecar kills it
      # (SIGTERM) and reports only a generic error, which classified as an
      # unknown application error that could not be retried.
      return "mcp_sidecar_failure" if generic && @required_mcp_never_connected

      declared
    end

    def agent_provider
      run.agent_provider.presence || workflow.agent_provider.presence || job.user.agent_provider
    end

    # The Workflow's model and effort belong to the Workflow's provider. A Run
    # routed to another provider (step-specific routing, or a failover away
    # from an unavailable provider) must not inherit a model name that
    # provider does not know.
    def model
      run.model.presence || (workflow.model.presence if workflow_provider_run?)
    end

    def effort_level
      run.effort_level.presence || (workflow.effort_level.presence if workflow_provider_run?)
    end

    def workflow_provider_run?
      run.agent_provider.blank? || workflow.agent_provider.blank? || run.agent_provider.to_s == workflow.agent_provider.to_s
    end

    def agent_adapter
      @agent_adapter ||= agent_adapter_for(parent_session_id)
    end

    def agent_adapter_for(resume_session_id)
      AgentProviders.for(agent_provider).new(
        run: run,
        workspace: workspace,
        parent_session_id: resumable_session_id(resume_session_id)
      )
    end

    # A session can only be resumed by the provider that created it. When
    # provider routing moves a workflow from one provider to another between
    # Steps, the upstream Step's session still belongs to the old provider:
    # Claude handed a Codex thread id answered "No conversation found" and the
    # implement Run failed at turn 0. Start a fresh session instead.
    def resumable_session_id(session_id)
      return session_id if session_id.blank?

      session_provider = ProviderSession.where(session_id: session_id).order(:id).last&.provider
      return session_id if session_provider.blank? || session_provider.to_s == agent_provider.to_s

      log("[session] not resuming #{session_provider} session #{session_id} with #{agent_provider}; " \
          "starting a fresh session", kind: "system")
      nil
    end

    def capture_mcp_sidecar_stderr
      stderr = McpSidecarLog.tail(run.id)
      return if stderr.blank?

      log("[mcp_sidecar_stderr]\n#{stderr}", kind: "system")
    end

    def log_mcp_required_tool_health(required_tools)
      required_tools = Array(required_tools).compact_blank.map(&:to_s)
      return [] if required_tools.empty?

      transcript = run.reload.provider_session&.transcript_jsonl.to_s
      summary = ClaudeTranscript.new(transcript).summary
      available = Array(summary.available_tools_at_init).map(&:to_s)
      transcript_calls = required_tools.select { |tool| mcp_tool_called?(summary.tool_call_counts.keys, tool) }
      persisted_calls = completed_persisted_mcp_tools(required_tools)
      called = required_tools.select { |tool| transcript_calls.include?(tool) || persisted_calls.key?(tool) }
      missing = required_tools - called
      status = missing.empty? ? "ok" : "missing"
      @required_mcp_never_connected = called.empty? && available.empty? &&
        !summary.mcp_tool_called? && summary.session_id.blank?
      evidence = required_tools.filter_map do |tool|
        sources = []
        sources << "transcript" if transcript_calls.include?(tool)
        if (usage = persisted_calls[tool])
          sources << "persisted_usage(#{usage.sidecar_mode || 'unknown_mode'})"
        end
        "#{tool}:#{sources.join('+')}" if sources.any?
      end
      log(
        "[mcp_required_health] status=#{status} server=syrus-mcp-sidecar required=#{required_tools.join(',')} missing=#{missing.join(',')} called=#{called.join(',')} evidence=#{evidence.join(',')} available_count=#{available.size} mcp_tool_called=#{summary.mcp_tool_called?} session_id=#{summary.session_id || '(none)'}",
        kind: "system"
      )
      missing
    rescue StandardError => e
      # Fail open. This is a detector, not the work: if it cannot read the
      # transcript it knows nothing about what the agent did, and reporting
      # every required tool as missing turns an unreadable transcript into a
      # failed step for work that very likely succeeded.
      log("[mcp_required_health] failed to inspect transcript: #{e.class}: #{e.message} " \
          "-- treating required tools as satisfied", kind: "system")
      []
    end

    # A required tool the agent did call, but whose call failed and never
    # completed -- the sidecar timed out or errored -- is an infrastructure
    # failure, not a reviewer that skipped its submission. Classifying it as
    # missing_required_tool_call counted it toward the repeated-missing limit
    # and failed a Job whose reviews were being done and submitted.
    def fail_for_missing_required_tools!(tools, message)
      tools = Array(tools).map(&:to_s)
      attempted = failed_required_mcp_tool_calls(tools)
      if attempted.any?
        fail_with!(:mcp_sidecar_failure,
                   "required MCP tool call(s) failed in the sidecar: #{attempted.join(', ')}",
                   evidence: { tools: attempted })
      end

      fail_with!(:missing_required_tool_call, message, evidence: { tools: tools })
    end

    def failed_required_mcp_tool_calls(tools)
      usages = run.mcp_tool_usages.where(surface: "workflow", normalized_tool_name: tools)
      completed = usages.where(status: "completed", error: false).distinct.pluck(:normalized_tool_name)
      failed = usages.where(status: "failed").or(usages.where(error: true)).distinct.pluck(:normalized_tool_name)
      tools & (failed - completed)
    end

    def completed_persisted_mcp_tools(required_tools)
      run.mcp_tool_usages
        .where(surface: "workflow", status: "completed", error: false, normalized_tool_name: required_tools)
        .order(created_at: :desc)
        .each_with_object({}) { |usage, matches| matches[usage.normalized_tool_name] ||= usage }
    end

    def mcp_tool_available?(available_tools, required_tool)
      available_tools.any? do |name|
        normalized_mcp_tool_match?(name, required_tool)
      end
    end

    def mcp_tool_called?(called_tools, required_tool)
      called_tools.any? do |name|
        normalized_mcp_tool_match?(name, required_tool)
      end
    end

    def normalized_mcp_tool_match?(name, required_tool)
      normalized = name.to_s
      normalized == required_tool ||
        normalized.end_with?("__#{required_tool}") ||
        normalized.end_with?(".#{required_tool}")
    end

    def required_mcp_tool_name(tool)
      Prompts::WorkflowMcpToolInstructions.tool_name_for(agent_provider, tool).presence || tool.to_s
    end

    # Session continuation. v1 contract: `--resume` only crosses Step
    # boundaries *within the same Workflow*. Cross-Workflow chains
    # (Initial → PrFeedback) start a fresh session — the
    # downstream prompt carries enough context (issue body +
    # comment + diff) without dragging hours-old conversation in.
    def parent_session_id
      return nil if agent_resume_disabled?

      explicit_parent_session_id || step.upstream_session_id
    end

    def explicit_parent_session_id
      return nil if agent_resume_disabled?

      run.parent_session_id.presence
    end

    def agent_resume_disabled?
      run.parent_session_id == DISABLE_AGENT_RESUME
    end

    # The provider adapter reports an unusable resume as a typed outcome, which
    # agent_result_failure declares as this Problem code; no log text is read.
    def agent_resume_unavailable_failure?(failure)
      failure.respond_to?(:problem) && failure.problem&.code == ProviderResumeUnavailable::CLASSIFICATION
    end

    # Disk exhaustion is decided from the filesystem, not from what a process
    # printed: statvfs (via `df`) the workspace, data-root and tmp mounts.
    def disk_nearly_full?(threshold: Steps::Grader::DISK_FULL_FREE_BYTES_THRESHOLD)
      paths = [ workspace.path.to_s, ENV["SYRUS_DATA_ROOT"], Dir.tmpdir ].compact_blank.select { |p| File.directory?(p) }
      paths.any? do |path|
        capture = ProcessRunner.new(
          env: {}, command: [ "df", "-Pk", path ], mounts: ProcessRunner.mounts(path),
          network: "grader", timeout: 30, kind: "filesystem"
        ).capture
        next false unless capture.success?

        available_kb = capture.stdout.lines.last.to_s.split[3]
        available_kb.to_s.match?(/\A\d+\z/) && available_kb.to_i * 1024 < threshold
      end
    rescue StandardError
      false
    end

    # Most recent successful Run among this Workflow's Steps of the given
    # kind(s), in Step order — used by downstream metadata-only steps
    # (summarize, summarize_amend, test_plan) to find the
    # upstream agentic session/diff/head SHA they resume from or verify against.
    def latest_succeeded_run_for(kinds)
      workflow.steps.where(kind: kinds)
        .order(:position)
        .flat_map { |step| step.runs.select(&:succeeded?) }
        .max_by(&:created_at)
    end

    def append_grade_failure_feedback(prompt)
      iterations = Array((workflow.artifacts || {})["iterations"])
      return prompt if iterations.empty?

      [
        prompt,
        Prompts::GradeFailureFeedback.new(
          iterations: iterations,
          log_manifest: materialized_grade_log_manifest,
          main_concern_already_reported: BaseBranchHealth.concern_reports.where(workflow_id: workflow.id).exists?
        ).to_s
      ].join("\n\n")
    end

    # Recreates every archived grader log in *this* step's workspace before
    # the prompt is composed, and returns the manifest describing them.
    #
    # Steps::GraderCollect already wrote these files, but in the workspace it
    # ran in: graders and repair steps fan out across workers, so the files
    # cannot be assumed present here. Rewriting them from the durable chunk
    # stream is cheap and idempotent, and it is what lets the prompt promise
    # the agent a path that actually resolves.
    def materialized_grade_log_manifest
      manifest = workflow.artifact(GraderLogArchive::MANIFEST_ARTIFACT_KEY).to_h
      return {} if manifest.blank?

      manifest.each_value do |entries|
        GraderLogArchive.materialize!(entries: entries, workspace_path: workspace.path)
      end
      manifest
    rescue StandardError => e
      Rails.logger.warn("[Steps::Base] grade log materialization failed for Step ##{step.id}: #{e.class}: #{e.message}")
      # The prompt still renders the previews and paths it has. A path that
      # did not materialize is handled by the prompt's own wording, which
      # tells the agent to re-run the grader command if the file is absent.
      manifest
    end

    # adversarial_review / visual_review verdicts of "needs_work" advance
    # the loop to another implement/respond iteration, but that iteration's
    # own prompt (issue text, PR comments, etc.) has no way to describe what
    # the reviewer actually flagged. Append it explicitly so the repair
    # iteration knows what to fix instead of just re-attempting the
    # original task blind. Only needs_work entries are actionable — an
    # approved/skipped verdict from an earlier, now-passed loop has nothing
    # left to address.
    def append_review_feedback(prompt)
      sections = [
        needs_work_review_section(
          "adversarial_review_iterations",
          "An independent adversarial-review agent examined the previous iteration and flagged issues that still need to be addressed:"
        ),
        needs_work_review_section(
          "security_review_iterations",
          "An independent security-review agent examined the previous iteration and flagged security issues that still need to be addressed:"
        ),
        needs_work_review_section("coworker_review_iterations", "The accountable coworker reviewer flagged issues that still need to be addressed:"),
        needs_work_review_section(
          "visual_review_iterations",
          "An independent visual-QA agent drove a browser against the previous iteration and flagged issues that still need to be addressed:"
        )
      ].compact

      return prompt if sections.empty?

      ([ prompt ] + sections).join("\n\n")
    end

    def needs_work_review_section(artifact_key, intro)
      all_entries = Array(workflow.artifact(artifact_key))
      approved_panel_iterations = all_entries.filter_map do |entry|
        next unless entry["aggregate"] && entry["verdict"] == "approved"

        [ entry["iteration"].to_i, entry["panel_id"] ]
      end
      iterations = all_entries.select do |entry|
        next false unless (entry["verdict"] || entry[:verdict]) == "needs_work"
        next true unless entry["panel_id"]

        !approved_panel_iterations.include?([ entry["iteration"].to_i, entry["panel_id"] ])
      end
      Prompts::ReviewFeedback.new(intro: intro, iterations: iterations).to_s
    end

    def collect_injected_context
      tool = McpToolContext.from_run(run)
      context = Syrus::Plugin::Context::JobContext.new(
        repository:, job:, agent_actor: tool.agent_actor, capability_scopes: tool.capability_scopes
      )
      Syrus::Plugin::Dispatch.call(:ecosystem, :prompt_context, context)
    end

    # ---- Workspace + git helpers ----

    # `git diff origin/<default>...HEAD` for what THIS branch
    # contributed since it diverged from default. Three-dot — what
    # GitHub's "Files changed" tab shows.
    #
    # Uses a non-streaming GitRunner: the diff is captured as the
    # return value (stored on Run#agent_diff and rendered on the Job
    # page's dedicated diff panel). Streaming the output through the
    # log_sink would also dump the entire diff into the transcript,
    # which (a) bloats JobLog rows on large changes and (b) duplicates
    # data that already lives in Run#agent_diff. Mirror the same
    # capture-only pattern head_sha uses below.
    def diff_against_default
      diff_against_ref(default_branch_ref)
    end

    def diff_against_sha(sha)
      GitRunner.new.run("-c", "core.quotePath=false", "diff", "#{sha}...HEAD", chdir: workspace.path.to_s)
    end

    def diff_against_ref(ref)
      GitRunner.new.run("-c", "core.quotePath=false", "diff", "#{ref}...HEAD", chdir: workspace.path.to_s)
    end

    def default_branch_ref
      # For fork→upstream Jobs this resolves to the fetched upstream tip
      # (`upstream/<default>`) so the agent diff and the branch-history check
      # are measured against the upstream base, not the fork's default.
      workspace.base_ref
    end

    def head_sha
      GitRunner.new.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip
    end

    def fetch_issue
      return job.synthetic_issue if job.cron? || job.direct?
      GithubClient.for(repository: repository, user: job.user).fetch_issue(repository.slug, job.issue_number)
    end

    # Last N non-merge commits on the working branch. Best-effort — returns []
    # rather than crashing if the workspace isn't set up or git log fails.
    def recent_branch_commits(limit: 10)
      workspace.setup
      raw = GitRunner.new.run(
        "log", "--no-merges", "-n", limit.to_s, "--format=%H%x09%s", "HEAD",
        chdir: workspace.path.to_s
      )
      raw.each_line.map do |line|
        sha, subject = line.chomp.split("\t", 2)
        { sha: sha, subject: subject }
      end
    rescue StandardError => e
      log("[#{step.kind}] could not read commit history: #{e.class}: #{e.message}")
      []
    end

    def streaming_git(env: {})
      GitRunner.new(log_sink: ->(line) { log(line.chomp, kind: "system") }, env: env)
    end

    # Shared lifecycle for agentic steps that are expected to change
    # the repository: prepare the workspace, compose/persist any prompt
    # state supplied by the concrete step, invoke the agent, commit its
    # edits, verify git history, and capture the GitHub-style diff.
    def perform_agentic_change_step(log_message:, commit_message:, require_step_diff: false)
      workspace.setup
      yield if block_given?

      log(log_message)
      base_sha = head_sha
      begin
        run_agent(prompt: run.prompt)
      rescue AgentTimedOut => e
        capture_committed_agent_timeout_result!(base_sha: base_sha, exception: e)
        return
      end
      commit_agent_changes(commit_message)
      assert_branch_history_intact!

      diff = diff_against_default
      raise_no_changes_produced! if diff.blank?

      step_diff = diff_against_sha(base_sha)
      raise_no_changes_produced! if require_step_diff && step_diff.blank?

      current_head_sha = head_sha
      run.update!(agent_diff: diff, head_sha: current_head_sha, base_sha: base_sha, step_agent_diff: step_diff)
      persist_diff_review_version!(base_sha: base_sha, head_sha: current_head_sha, diff: step_diff)
      publish_run_checkpoint!
    end

    def capture_committed_agent_timeout_result!(base_sha:, exception:)
      status = GitRunner.new.run("status", "--porcelain", chdir: workspace.path.to_s)
      if status.strip.present?
        log("[#{step.kind}] agent timed out with uncommitted workspace changes; refusing partial capture")
        raise exception
      end

      assert_branch_history_intact!

      step_diff = diff_against_sha(base_sha)
      if step_diff.blank?
        log("[#{step.kind}] agent timed out without a committed diff for this step")
        raise exception
      end

      diff = diff_against_default
      if diff.blank?
        log("[#{step.kind}] agent timed out after a commit, but the branch has no diff against #{default_branch_ref}")
        raise exception
      end

      current_head_sha = head_sha
      run.update!(agent_diff: diff, head_sha: current_head_sha, base_sha: base_sha, step_agent_diff: step_diff)
      persist_diff_review_version!(base_sha: base_sha, head_sha: current_head_sha, diff: step_diff)
      step.update!(details: step.details.to_h.merge(
        "captured_after_agent_timeout" => true,
        "captured_after_agent_timeout_at" => Time.current.iso8601
      ))
      log("[#{step.kind}] agent timed out after committing a clean diff; captured committed result for downstream validation")
      publish_run_checkpoint!
    end

    def raise_no_changes_produced!
      return if no_changes_confirmed_not_broken?

      if AgenticWaitingNoDiffDetector.detect?(run)
        run.update!(agent_outcome: "agent_gave_up_waiting")
        raise AgentGaveUpWaiting,
              "agent ended with no repository diff after expecting a background command or ScheduleWakeup to continue this Step Run"
      end

      run.update!(agent_outcome: "no_changes_produced")
      raise NoChangesProduced, "agent produced no changes"
    end

    def cannot_proceed_reported?
      workflow.reload.artifact("cannot_proceed").to_h["run_id"].to_i == run.id
    end

    def cannot_proceed_reason
      workflow.artifact("cannot_proceed").to_h["reason"].presence || "agent reported it cannot proceed"
    end

    # Most agentic steps treat "no diff" as a real failure (or, for a skill's
    # read-only investigation, a distinct happy path handled elsewhere) --
    # base has no opinion either way. A step that repairs one specific,
    # already-diagnosed failure (e.g. landing_fix repairing a failed grader
    # loop iteration) can legitimately conclude there is nothing to fix: the
    # failure it was asked to repair turned out to be transient or
    # infrastructure-caused rather than a code defect, and it said so through
    # a real, audited signal (e.g. filing report_main_concern) rather than
    # merely giving up. Only override this to recognize that signal for a
    # step whose job is repairing a specific diagnosed failure -- never as a
    # generic "trust the agent's word for it" escape hatch.
    def no_changes_confirmed_not_broken?
      false
    end

    def publish_run_checkpoint!
      RunCheckpointPublisher.publish!(run: run, workspace: workspace, log: method(:log))
    end

    def persist_diff_review_version!(base_sha:, head_sha:, diff:)
      files = DiffReviewVersions::UnifiedDiffFiles.parse(diff)
      if files.any?
        DiffReviewVersions::Creator.call(
          job: job,
          workflow: workflow,
          run: run,
          base_sha: base_sha,
          head_sha: head_sha,
          base_ref: job.mergeability_base_ref.presence || job.target_branch.presence || job.base_default_branch,
          head_ref: job.branch_name,
          files: files,
          trigger_kind: workflow.trigger_kind,
          label: Workflow::TriggerKind.diff_review_version_label_for(workflow.trigger_kind, job: job),
          reason: workflow.trigger_kind
        )
      end

      persist_all_changes_diff_review_version!(head_sha: head_sha)
    rescue => e
      log("[#{step.kind}] could not persist diff review version: #{e.class}: #{e.message}", kind: "system")
    end

    def persist_all_changes_diff_review_version!(head_sha:)
      base_ref = WorkflowWorkspace.base_ref_for(job, workflow: workflow)
      full_diff = diff_against_ref(base_ref)
      files = DiffReviewVersions::UnifiedDiffFiles.parse(full_diff)
      return if files.empty?

      base_sha = GitRunner.new.run("merge-base", base_ref, "HEAD", chdir: workspace.path.to_s).strip
      DiffReviewVersions::Creator.call(
        job: job,
        workflow: workflow,
        run: run,
        base_sha: base_sha,
        head_sha: head_sha,
        base_ref: job.mergeability_base_ref.presence || job.target_branch.presence || job.base_default_branch,
        head_ref: job.branch_name,
        files: files,
        trigger_kind: workflow.trigger_kind,
        label: "All changes",
        reason: "source_diff",
        metadata: { "range_kind" => "all_changes" },
        source_key: "all_changes"
      )
    end

    def persist_pushed_all_changes_version!
      persist_all_changes_diff_review_version!(head_sha: head_sha)
    rescue => e
      log("[#{step.kind}] could not persist pushed All changes version: #{e.class}: #{e.message}", kind: "system")
    end

    def restore_run_checkpoint_if_needed!(source_run, context:)
      expected_sha = source_run&.head_sha.to_s.strip
      return if expected_sha.blank?
      return if workspace_contains_sha?(expected_sha)

      if workflow_branch_contains_sha?(expected_sha)
        checkout_workflow_branch!
        log("#{context}: restored checkout to #{workspace.branch_name} containing Run ##{source_run.id} head #{expected_sha.first(12)}", kind: "system")
        return
      end

      checkpoint = source_run.run_checkpoint
      checkpoint_error = nil
      if checkpoint&.published?
        begin
          restore_published_run_checkpoint!(checkpoint, expected_sha: expected_sha, context: context)
          return
        rescue GitRunner::GitError, StepFailed => e
          checkpoint_error = e
          log("#{context}: could not restore #{checkpoint.remote_ref}: #{e.class}: #{e.message}; evaluating the current workflow source snapshot", kind: "system")
        end
      end

      begin
        return if restore_source_snapshot_if_valid!(source_run, expected_sha: expected_sha, context: context)
      rescue WorkflowSourceSnapshots::InfrastructureStateError => e
        details = checkpoint_error ? "checkpoint restore failed (#{checkpoint_error.class}: #{checkpoint_error.message}); " : ""
        raise WorkflowSourceSnapshots::InfrastructureStateError,
              "#{context}: #{details}workflow source snapshot restore failed (#{e.message})"
      end

      details = checkpoint_error ? "checkpoint restore failed (#{checkpoint_error.class}: #{checkpoint_error.message}) and " : ""
      raise WorkflowSourceSnapshots::InfrastructureStateError,
            "#{context}: Run ##{source_run.id} head #{expected_sha} is absent from the workspace; #{details}no trusted workflow source snapshot is available"
    end

    def restore_published_run_checkpoint!(checkpoint, expected_sha:, context:)
      authenticated_git("git_checkpoint_restore") do |url|
        streaming_git.run("fetch", url, checkpoint.remote_ref, chdir: workspace.path.to_s,
          env: { "GIT_TERMINAL_PROMPT" => "0" })
      end
      fetched_sha = GitRunner.new.run("rev-parse", "FETCH_HEAD", chdir: workspace.path.to_s).strip
      unless fetched_sha == checkpoint.commit_sha && fetched_sha == expected_sha
        raise StepFailed,
              "#{context} checkpoint #{checkpoint.remote_ref} resolved to #{fetched_sha}, " \
              "expected #{expected_sha}"
      end

      checkout_workflow_branch_at!(expected_sha)
      log("#{context}: restored workspace from #{checkpoint.remote_ref} at #{expected_sha.first(12)}", kind: "system")
    end

    def restore_source_snapshot_if_valid!(source_run, expected_sha:, context:)
      snapshot = WorkflowSourceSnapshots.current_for(workflow)
      return false unless snapshot

      log("#{context}: checkpoint unavailable; evaluating workflow source snapshot ##{snapshot.id} #{snapshot.source_ref}@#{snapshot.source_sha}", kind: "system")
      authenticated_git("git_source_snapshot_restore") do |url|
        streaming_git.run("fetch", url, snapshot.source_ref, chdir: workspace.path.to_s,
          env: { "GIT_TERMINAL_PROMPT" => "0" })
      end

      git = GitRunner.new
      fetched_sha = git.run("rev-parse", "FETCH_HEAD", chdir: workspace.path.to_s).strip
      fetched_tree = git.run("rev-parse", "FETCH_HEAD^{tree}", chdir: workspace.path.to_s).strip
      unless fetched_sha == snapshot.source_sha
        raise WorkflowSourceSnapshots::InfrastructureStateError,
              "#{context}: source snapshot ##{snapshot.id} ref resolved to #{fetched_sha}, expected #{snapshot.source_sha}"
      end
      unless snapshot.tree_sha.present? && fetched_tree == snapshot.tree_sha
        raise WorkflowSourceSnapshots::InfrastructureStateError,
              "#{context}: source snapshot ##{snapshot.id} tree resolved to #{fetched_tree}, expected #{snapshot.tree_sha.presence || 'recorded tree identity'}"
      end

      git.run("merge-base", "--is-ancestor", expected_sha, fetched_sha, chdir: workspace.path.to_s)
      checkout_workflow_branch_at!(fetched_sha)
      log("#{context}: restored Run ##{source_run.id} through trusted workflow source snapshot ##{snapshot.id} at #{fetched_sha.first(12)} (validated ref, tree, workflow ownership, and ancestry from #{expected_sha.first(12)})", kind: "system")
      true
    rescue GitRunner::GitError => e
      raise WorkflowSourceSnapshots::InfrastructureStateError,
            "#{context}: source snapshot ##{snapshot&.id} is not a validated descendant of Run ##{source_run.id} head #{expected_sha}: #{e.message}"
    end

    def checkout_workflow_branch_at!(sha)
      streaming_git.run(
        "checkout", "-B", workspace.branch_name, sha,
        chdir: workspace.path.to_s
      )
    end

    def checkout_workflow_branch!
      streaming_git.run("switch", "--", workspace.branch_name, chdir: workspace.path.to_s)
    end

    # True when the workflow branch holds any work of its own. A fresh clone that
    # checked out the branch off the base -- the state a worker hop leaves behind
    # -- has nothing ahead of base and answers false. Errs toward "there is work
    # here": if this cannot be determined, nothing is clobbered.
    def workflow_branch_has_commits_ahead_of_base?
      base = workspace.base_ref.to_s
      return true if base.blank?

      count = GitRunner.new.run(
        "rev-list", "--count", "#{base}..refs/heads/#{workspace.branch_name}",
        chdir: workspace.path.to_s
      ).to_s.strip
      count.present? && count != "0"
    rescue GitRunner::GitError
      true
    end

    def workflow_branch_contains_sha?(expected_sha)
      git = GitRunner.new
      branch_ref = "refs/heads/#{workspace.branch_name}"
      git.run("rev-parse", "--verify", branch_ref, chdir: workspace.path.to_s)
      git.run("merge-base", "--is-ancestor", expected_sha, branch_ref, chdir: workspace.path.to_s)
      true
    rescue GitRunner::GitError
      false
    end

    def workspace_contains_sha?(expected_sha)
      actual_sha = head_sha
      return true if actual_sha == expected_sha

      GitRunner.new.run("merge-base", "--is-ancestor", expected_sha, actual_sha, chdir: workspace.path.to_s)
      true
    rescue GitRunner::GitError
      amended_commit?(expected_sha, actual_sha)
    end

    # `git commit --amend` (Steps::Summarize/SummarizeAmend rewriting the
    # implement commit's message to the agent-authored PR title) replaces
    # expected_sha with a new SHA sharing its parent, so the ordinary
    # ancestor check above sees two unrelated siblings and reports the
    # workspace as missing the validated head -- even though the tree it
    # committed is right there under a new message. Recognize that specific
    # shape (same parent, same tree) as "already contains it" so a later
    # checkpoint restore (e.g. Steps::PrOpen's opportunistic recovery) can't
    # discard the rewritten commit message and resurrect the placeholder one.
    def amended_commit?(expected_sha, actual_sha)
      git = GitRunner.new
      expected_parent = git.run("rev-parse", "#{expected_sha}^", chdir: workspace.path.to_s).strip
      actual_parent   = git.run("rev-parse", "#{actual_sha}^", chdir: workspace.path.to_s).strip
      return false unless expected_parent == actual_parent

      expected_tree = git.run("rev-parse", "#{expected_sha}^{tree}", chdir: workspace.path.to_s).strip
      actual_tree   = git.run("rev-parse", "#{actual_sha}^{tree}", chdir: workspace.path.to_s).strip
      expected_tree == actual_tree
    rescue GitRunner::GitError
      false
    end

    # `git:` is a keyword rather than a second positional argument on purpose.
    # Steps::PrOpen and Steps::Push each used to redefine this name with the
    # signature `(git, operation_type)` so they could pass their streaming git
    # -- which silently changed the contract for every inherited caller. The
    # checkpoint restore in this class called it with one argument and died
    # with `ArgumentError: wrong number of arguments (given 1, expected 2)` in
    # exactly the two steps that publish a branch. A keyword default lets a
    # caller supply its own runner without changing the arity anyone else sees.
    # Both variations a step ever needs -- its own git runner, and a
    # repository other than the Job's (fork -> upstream fetches) -- are
    # keywords with defaults, so there is one name and one arity for
    # everyone. Steps::PrOpen and Steps::Push previously redefined this name
    # with `(git, operation_type)` and Steps::PrOpen carried a second
    # `authenticated_git_for(repo, git, operation_type)` besides; the
    # redefinition broke every inherited caller (see
    # spec/architecture/step_helper_signatures_spec.rb).
    def authenticated_git(operation_type, git: GitRunner.new, repository: self.repository, &block)
      GithubAuthenticatedGit.run(
        repository: repository,
        user: job.user,
        git: git,
        operation_type: operation_type,
        log: method(:log),
        &block
      )
    end

    # Agent edits files; we commit them locally with a readable fallback
    # subject. Downstream summarize steps may rewrite the latest commit
    # message before push/open, but intermediate commits can still appear in
    # GitHub history, so the fallback must be reviewer-facing.
    def commit_agent_changes(commit_message)
      chdir = workspace.path.to_s
      git = streaming_git
      status = git.run("status", "--porcelain", chdir: chdir)
      return if status.strip.empty?

      git.run("add", "-A", chdir: chdir)
      git.configure_author(BotIdentity.for(job), chdir: chdir)
      git.run("commit", "-m", commit_message, chdir: chdir)
    end

    def job_commit_subject(prefix, title: job.title)
      base = title.to_s.squish.presence
      subject = [ prefix, job.slug, base ].compact_blank.join(": ")
      subject.truncate(160)
    end

    # Defensive check: the agent didn't run a `git checkout
    # --orphan` or equivalent that severs HEAD's history from
    # default branch. Same outcome label as RunJob's existing
    # check (`git_state_corrupt`) so the dashboard can tell this
    # class of failure apart from generic AgentRunFailed.
    class AgentBrokeGitState < StepFailed
      problem_code :git_state_corrupt
    end

    # A merge-base failure has two very different causes, and `git
    # merge-base` reports both the same way (nonzero exit): either (a) both
    # refs resolve but share no history — the agent genuinely detached/
    # orphaned the branch — or (b) `base_ref` itself doesn't resolve locally
    # at all. (b) is not evidence the agent did anything: for a stack-child
    # Job, `base_ref` is a parent Job's branch rather than the default
    # branch, and the workspace it's checked in a fresh clone doesn't happen
    # again on retry Runs within the same Workflow — reused verbatim, never
    # re-fetched. A ref that genuinely exists on origin can still be absent
    # here. Reported as `workspace_checkout_invalid` (retryable, run-scoped)
    # rather than `git_state_corrupt` (non-retryable, workflow-scoped) so it
    # doesn't get treated as agent-caused corruption.
    class BranchHistoryBaseUnresolvable < StepFailed
      problem_code :workspace_checkout_invalid
    end

    def assert_branch_history_intact!
      # Use the remote-tracking ref (`origin/<default>`), not the bare
      # local branch name. WorkflowWorkspace clones with
      # `--branch <effective_base_branch>` — which for stacked-PR Jobs
      # is the parent stack branch, not master. In that case the local
      # repo has no `master` ref at all and a bare `git merge-base
      # master HEAD` exits 128 ("Not a valid object name"), false-
      # positively flagging perfectly normal agent work as corrupt
      # git state. `refs/remotes/origin/<default>` is always present
      # after clone regardless of which branch was checked out.
      base_ref = default_branch_ref
      ensure_history_check_base_ref_resolvable!(base_ref)
      # Non-streaming: we only care about success-or-raise here. The
      # merge-base SHA (the only output of this command) isn't useful
      # in the transcript and just adds noise above the agent_diff.
      GitRunner.new.run("merge-base", base_ref, "HEAD", chdir: workspace.path.to_s)
    rescue GitRunner::GitError
      run.update!(agent_outcome: "git_state_corrupt")
      raise AgentBrokeGitState,
            "agent's branch has no common ancestor with #{base_ref} — orphan/detached state. " \
            "Likely cause: agent ran `git checkout --orphan`, `git reset --hard <unrelated>`, or similar."
    end

    # Confirms `base_ref` actually resolves in this workspace before we ask
    # `git merge-base` to compare against it. If it doesn't, fetch the exact
    # ref from its remote and check again — self-healing the common "ref
    # exists on origin but this on-disk clone never fetched it" case — before
    # giving up with a distinct, retryable error that doesn't blame the
    # agent.
    def ensure_history_check_base_ref_resolvable!(base_ref)
      return if git_ref_resolves?(base_ref)

      log("[#{step.kind}] base ref #{base_ref} not present in workspace; fetching before verifying branch history", kind: "system")
      fetch_history_check_base_ref!(base_ref)
      return if git_ref_resolves?(base_ref)

      raise BranchHistoryBaseUnresolvable,
            "could not resolve base ref #{base_ref} in the workspace, even after fetching it — " \
            "this is a missing or stale ref, not evidence that the agent corrupted git history."
    end

    def git_ref_resolves?(ref)
      GitRunner.new.run("rev-parse", "--verify", "--quiet", ref, chdir: workspace.path.to_s)
      true
    rescue GitRunner::GitError
      false
    end

    def fetch_history_check_base_ref!(base_ref)
      remote, branch = base_ref.to_s.split("/", 2)
      return if remote.blank? || branch.blank?

      fetch_repository = remote == "upstream" ? job.base_repository : repository
      authenticated_git("git_history_check_base_fetch", repository: fetch_repository) do |url|
        streaming_git.run(
          "fetch", "--no-tags", url,
          "+refs/heads/#{branch}:refs/remotes/#{remote}/#{branch}",
          chdir: workspace.path.to_s,
          env: { "GIT_TERMINAL_PROMPT" => "0" }
        )
      end
    rescue GitRunner::GitError => e
      log("[#{step.kind}] could not fetch base ref #{base_ref}: #{e.message}", kind: "system")
    end

    # ---- Chain control ----

    # Skip every downstream step in the linear chain. Used by
    # steps that have determined their successors have nothing to
    # do (e.g. AutoRebase that succeeded cleanly leaves
    # AgentRebase + ForcePush with no work). Real cancellation means
    # interruption; intentional no-op tails use Step#skipped so recovered
    # workflows do not confuse omitted work with unpublished work.
    #
    # Idempotent — already-terminal steps are left alone. Walks
    # the linear chain via next_step pointer; a v3 graph would
    # need a graph-traversal version of this.
    #
    # `supersede_retry_until_barriers:` is for callers whose skip is not a
    # dirty interruption but an intentional "this whole tail is a no-op" —
    # PreflightGraderCollect's all-graders-passed path is the motivating
    # case. Without it, a skipped retry_until barrier step (grader_collect,
    # grade) still reads as "uncleared" to Workflow#uncleared_retry_until_barrier?,
    # which hard-fails an otherwise-successful workflow. Leave it false for
    # ordinary skip paths so a genuinely dirty barrier still fails loudly.
    def cancel_downstream!(reason: nil, supersede_retry_until_barriers: false)
      Step.suppress_cancel_cascade do
        cursor = step.next_step
        while cursor
          if supersede_retry_until_barriers && retry_until_barrier_step?(cursor)
            mark_retry_until_barrier_superseded!(cursor)
          end
          if cursor.may_skip?
            log("[#{step.kind}] skipping downstream step ##{cursor.id} (#{cursor.kind})#{reason ? ': ' + reason : ''}")
            cursor.skip_with_reason!(reason || "downstream_not_needed")
          end
          cursor = cursor.next_step
        end
      end
    end

    def retry_until_barrier_step?(step)
      step.loop_id.present? && Step::Kind.fetch(step.kind).fail_policy == :loop_iteration
    rescue ArgumentError
      false
    end

    def mark_retry_until_barrier_superseded!(step)
      return if step.retry_until_barrier_superseded?

      step.details = step.details.to_h.merge(Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true)
      step.save! unless step.may_skip?
    end
  end
end
