require "rails_helper"

RSpec.describe Steps::Base, :ci_only do
  let(:job)      { Factories.job }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial") }
  let(:step)     { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let(:run)      do
    Factories.run(job: job, step: step, trigger_kind: "initial").tap { |r| r.start!; r.save! }
  end

  # Concrete subclass so we can exercise Base's helpers without
  # invoking real handlers' git/claude side-effects.
  let(:handler_class) do
    Class.new(described_class) do
      def call(**options)
        run_agent(**options)
      end
      public :log, :parent_session_id, :buffered_log_sink, :agent_provider, :model, :effort_level,
             :agent_adapter, :perform_agentic_change_step, :commit_agent_changes,
             :workspace_contains_sha?, :restore_run_checkpoint_if_needed!, :head_sha
    end
  end
  let(:handler) { handler_class.new(run) }

  describe "force push failure classification" do
    let(:workflow) { Workflows::Rebase.instantiate(job: job) }
    let(:step) { workflow.steps.find_by!(kind: "force_push") }
    let(:run) { Factories.run(job: job, step: step, trigger_kind: workflow.trigger_kind, state: "running") }
    let(:handler) { Steps::ForcePush.new(run) }

    def attempt_push(output, kind: nil)
      workspace = WorkflowWorkspace.new(workflow)
      allow(workspace).to receive(:setup)
      allow(handler).to receive(:workspace).and_return(workspace)
      error = GitRunner::GitError.new([ "push" ], 1, output, kind: kind)
      allow(GithubAuthenticatedGit).to receive(:run).and_raise(error)
      handler.call
    end

    # Each reason token in isolation, exactly as git renders it — in
    # parentheses after "[rejected]". "non-fast-forward" is the one
    # force_push and stack_force_push used to drop, so a bare non-ff was
    # re-raised as a raw GitError instead of the intended StepFailed.
    [ "non-fast-forward", "fetch first", "stale info", "needs force" ].each do |reason|
      it "classifies a #{reason.inspect} rejection" do
        expect { attempt_push("! [rejected]        HEAD -> branch (#{reason})", kind: :push_rejected) }.to raise_error(Steps::Base::StepFailed) { |error|
          expect(error.cause).to have_attributes(kind: :push_rejected)
        }
      end
    end

    it "does not classify an unrelated git error as a push rejection" do
      expect { attempt_push("fatal: unable to access remote") }.to raise_error(GitRunner::GitError)
    end

    # Regression: a transient GitHub 5xx surfaces as "[remote rejected]"
    # (a server-side refusal, not a local non-fast-forward/lease check) and
    # the old pattern's bare /rejected/i matched the generic "rejected" token
    # in that line, misdiagnosing a transient outage as a real force-with-lease
    # conflict and discarding completed rebase work instead of retrying.
    it "does not classify a GitHub 5xx '[remote rejected]' failure as a push rejection" do
      message = <<~OUTPUT
        remote: Internal Server Error
        To github.com:owner/repo.git
         ! [remote rejected] syrus/direct-5004 -> syrus/direct-5004 (Internal Server Error)
        error: failed to push some refs to 'github.com:owner/repo.git'
      OUTPUT

      expect { attempt_push(message) }.to raise_error(GitRunner::GitError)
    end

    it "still classifies a genuine local rejection even when 'remote rejected' also appears elsewhere in the output" do
      message = <<~OUTPUT
        remote: Internal Server Error
         ! [remote rejected] other-branch -> other-branch (Internal Server Error)
         ! [rejected]        HEAD -> branch (non-fast-forward)
        error: failed to push some refs to 'github.com:owner/repo.git'
      OUTPUT

      expect { attempt_push(message, kind: :push_rejected) }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.cause).to have_attributes(kind: :push_rejected)
      }
    end

    # Regression: text that used to match no longer decides. A server hook
    # echoing git's reason token is not evidence that the remote moved.
    it "does not classify output that merely says (non-fast-forward) when no structured signal says so" do
      expect { attempt_push("remote: hook says (non-fast-forward)") }.to raise_error(GitRunner::GitError)
      expect { attempt_push("remote: hook says (fetch first)", kind: :transport_transient) }.to raise_error(GitRunner::GitError)
    end
  end

  describe "#log" do
    it "appends a JobLog with auto-incremented sequence" do
      handler.log("hello")
      handler.log("world")
      expect(run.job_logs.order(:sequence).pluck(:chunk)).to eq(%w[ hello world ])
    end

    it "skips blank chunks (would otherwise hit JobLog presence validation)" do
      expect { handler.log("") }.not_to change { run.job_logs.count }
      expect { handler.log("   \n\n  ") }.not_to change { run.job_logs.count }
    end

    it "still bumps the heartbeat on blank chunks (sign of life from upstream stream)" do
      run.update_columns(last_heartbeat_at: 1.hour.ago)
      freeze_time do
        handler.log("")
        expect(run.reload.last_heartbeat_at).to eq(Time.current)
      end
    end
  end

  describe "downstream cancellation after a manual run with no changes" do
    let(:workflow) { Workflows::ManualAgenticRun.instantiate(job: job) }
    let(:step) { workflow.steps.find_by!(kind: "manual_agentic_run") }
    let(:run) { Factories.run(job: job, step: step, trigger_kind: workflow.trigger_kind, state: "running") }
    let(:handler) { Steps::ManualAgenticRun.new(run) }
    let!(:downstream) { Enumerator.produce(step.next_step, &:next_step).take_while(&:present?) }

    around do |example|
      Dir.mktmpdir("syrus-manual-run") do |dir|
        @workspace_dir = Pathname.new(dir)
        example.run
      end
    end

    before do
      git = GitRunner.new
      git.run("init", "-q", "--initial-branch=main", chdir: @workspace_dir.to_s)
      git.run("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "--allow-empty", "-qm", "base", chdir: @workspace_dir.to_s)
      workspace = WorkflowWorkspace.new(workflow)
      allow(workspace).to receive(:setup)
      allow(workspace).to receive(:path).and_return(@workspace_dir)
      allow(workspace).to receive(:base_ref).and_return("main")
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:run_agent)
    end

    it "skips every downstream step in the chain" do
      handler.call
      expect(downstream).not_to be_empty
      expect(downstream.map(&:reload)).to all(be_skipped)
    end

    it "leaves the current step alone (it's still mid-execution)" do
      step.start!
      handler.call
      expect(step.reload).to be_running
    end

    it "is idempotent — already-terminal steps stay as they were" do
      downstream.first.update!(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      handler.call
      expect(downstream.first.reload).to be_succeeded
      expect(downstream.drop(1)).not_to be_empty
      expect(downstream.drop(1).map(&:reload)).to all(be_skipped)
    end

    it "logs each skipped step with the reason" do
      handler.call
      logs = run.job_logs.pluck(:chunk).join("\n")
      expect(downstream).not_to be_empty
      downstream.each do |skipped|
        reason = skipped.reload.details.fetch("skip_reason")
        expect(reason).to include("no changes")
        expect(logs).to include("skipping downstream step ##{skipped.id} (#{skipped.kind}): #{reason}")
      end
    end
  end

  describe "#parent_session_id resolution" do
    let!(:upstream_step) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
    let!(:current_step)  { Step.create!(workflow: workflow, kind: "summarize", position: 1) }
    before { upstream_step.update!(next_step_id: current_step.id) }

    it "is nil for the first step in a workflow" do
      run = Factories.run(job: job, step: upstream_step, trigger_kind: "initial")
      h = handler_class.new(run)
      expect(h.parent_session_id).to be_nil
    end

    it "is nil when upstream hasn't succeeded yet" do
      run = Factories.run(job: job, step: current_step, trigger_kind: "initial")
      h = handler_class.new(run)
      expect(h.parent_session_id).to be_nil
    end

    it "returns the upstream step's last successful run's session_id" do
      upstream_run = Factories.run(job: job, step: upstream_step, trigger_kind: "initial",
                                  state: "succeeded")
      ProviderSession.create!(resumable: upstream_run, session_id: "S-upstream", transcript_jsonl: "x")
      upstream_step.update!(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      current_run = Factories.run(job: job, step: current_step, trigger_kind: "initial")
      h = handler_class.new(current_run)
      expect(h.parent_session_id).to eq("S-upstream")
    end

    it "resumes summarize from implement when a non-agentic grade step is between them" do
      grade_step = Step.create!(workflow: workflow, kind: "grade", position: 1)
      current_step.update!(position: 2)
      upstream_step.update!(next_step_id: grade_step.id)
      grade_step.update!(next_step_id: current_step.id)
      upstream_run = Factories.run(job: job, step: upstream_step, trigger_kind: "retry",
                                  state: "succeeded")
      ProviderSession.create!(resumable: upstream_run, session_id: "S-implement", transcript_jsonl: "x")
      upstream_step.update!(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      grade_step.update!(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      current_run = Factories.run(job: job, step: current_step, trigger_kind: "retry")
      h = handler_class.new(current_run)

      expect(h.parent_session_id).to eq("S-implement")
    end

    it "an explicit run.parent_session_id wins over the chain" do
      run = Factories.run(job: job, step: current_step, trigger_kind: "manual",
                        parent_session_id: "S-explicit")
      h = handler_class.new(run)
      expect(h.parent_session_id).to eq("S-explicit")
    end

    it "treats the no-resume sentinel as an explicit nil parent" do
      upstream_run = Factories.run(job: job, step: upstream_step, trigger_kind: "initial",
                                  state: "succeeded")
      ProviderSession.create!(resumable: upstream_run, session_id: "S-upstream", transcript_jsonl: "x")
      upstream_step.update!(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      current_run = Factories.run(job: job, step: current_step, trigger_kind: "initial",
                                parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
      h = handler_class.new(current_run)

      expect(h.parent_session_id).to be_nil
    end
  end

  describe "#agent_provider" do
    it "prefers the Run provider" do
      workflow.update!(agent_provider: "claude")
      run.update!(agent_provider: "codex")
      expect(handler.agent_provider).to eq("codex")
    end
  end

  describe "#model" do
    it "prefers the Run model" do
      workflow.update!(model: "sonnet")
      run.update!(model: "opus")
      expect(handler.model).to eq("opus")
    end

    it "falls back to the Workflow model when the Run has none" do
      workflow.update!(model: "sonnet")
      expect(handler.model).to eq("sonnet")
    end

    it "is nil when neither Run nor Workflow has one set" do
      expect(handler.model).to be_nil
    end

    # A Run routed to another provider than its Workflow's (a failover away
    # from an unavailable provider) must not inherit a model that belongs to
    # the Workflow's provider.
    it "does not inherit the Workflow model or effort for a Run on another provider" do
      workflow.update!(agent_provider: "codex", model: "gpt-5.1", effort_level: "high")
      run.update!(agent_provider: "claude")

      expect(handler.model).to be_nil
      expect(handler.effort_level).to be_nil

      run.update!(agent_provider: "codex")
      expect(handler_class.new(run).model).to eq("gpt-5.1")
      expect(handler_class.new(run).effort_level).to eq("high")
    end
  end

  describe "#effort_level" do
    it "prefers the Run effort_level" do
      workflow.update!(effort_level: "medium")
      run.update!(effort_level: "high")
      expect(handler.effort_level).to eq("high")
    end

    it "falls back to the Workflow effort_level when the Run has none" do
      workflow.update!(effort_level: "medium")
      expect(handler.effort_level).to eq("medium")
    end

    it "is nil when neither Run nor Workflow has one set" do
      expect(handler.effort_level).to be_nil
    end
  end

  describe "#agent_adapter" do
    it "builds the adapter for the resolved provider" do
      run.update!(agent_provider: "codex")
      expect(handler.agent_adapter).to be_a(AgentProviders::Codex)
    end

    # Production: provider routing moved a workflow from codex to claude
    # between implement iterations, and Claude was asked to resume the Codex
    # thread ("No conversation found"), failing the Run at turn 0.
    it "does not resume a session that belongs to a different provider" do
      upstream_run = Factories.run(job: job, step: step, trigger_kind: "initial", state: "succeeded")
      ProviderSession.create!(resumable: upstream_run, provider: "codex", session_id: "01a206e4-thread", transcript_jsonl: "x")
      current = Factories.run(job: job, step: step, trigger_kind: "initial", agent_provider: "claude",
                            parent_session_id: "01a206e4-thread")

      adapter = handler_class.new(current).agent_adapter
      allow(adapter).to receive(:invoke)

      adapter.run(prompt: "continue", log_sink: ->(*) { })

      expect(adapter).to have_received(:invoke).with(hash_including(resume_session_id: nil))
    end

    it "resumes a session from the same provider" do
      upstream_run = Factories.run(job: job, step: step, trigger_kind: "initial", state: "succeeded")
      ProviderSession.create!(resumable: upstream_run, provider: "claude", session_id: "S-same", transcript_jsonl: "x")
      current = Factories.run(job: job, step: step, trigger_kind: "initial", agent_provider: "claude",
                            parent_session_id: "S-same")

      adapter = handler_class.new(current).agent_adapter
      allow(adapter).to receive(:invoke)

      adapter.run(prompt: "continue", log_sink: ->(*) { })

      expect(adapter).to have_received(:invoke).with(hash_including(resume_session_id: "S-same"))
    end
  end

  describe "#run_agent" do
    let(:fake_result) do
      AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: "done",
        session_id: nil
      )
    end

    it "passes the operator turn limit through to the adapter for this Run" do
      run.update!(artifacts: { "operator_retry" => { "max_turns" => 320 } })
      adapter = instance_double(AgentProviders::Base, record_result!: fake_result)
      allow(handler).to receive(:agent_adapter).and_return(adapter)
      expect(adapter).to receive(:run).with(hash_including(max_turns: 320)).and_return(fake_result)

      handler.call(prompt: "continue", max_turns: 160)
    end

    it "remembers the exhausted step limit when it differs from the user default" do
      exhausted = AgentInvocation::Result.new(turns: 160, exit_status: 1, timed_out: false,
        is_error: true, outcome: "error_max_turns", final_text: nil, session_id: nil)
      adapter = instance_double(AgentProviders::Base, run: exhausted, record_result!: exhausted)
      allow(handler).to receive(:agent_adapter).and_return(adapter)

      expect { handler.call(prompt: "continue", max_turns: 160) }.to raise_error(Steps::Base::StepFailed)
      expect(run.reload.artifacts).to include("exhausted_turn_budget" => 160)
    end

    it "prepends the live environment snapshot to the adapter prompt" do
      fake_adapter = instance_double(AgentProviders::Base)
      received_prompt = nil
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run) do |prompt:, **|
        received_prompt = prompt
        fake_result
      end
      allow(fake_adapter).to receive(:record_result!).and_return(fake_result)

      handler.call(prompt: "repair the aqueduct")

      expect(received_prompt).to start_with("Agent environment snapshot:")
      expect(received_prompt).to include("Repository: #{job.repository.slug}")
      expect(received_prompt).to include("Workflow: #{workflow.slug} trigger=initial")
      expect(received_prompt).to include("MCP/tools: run sidecar `syrus-mcp-sidecar`")
      expect(received_prompt).to include("repair the aqueduct")
    end

    it "passes nil model/effort_level through to the adapter when neither Run nor Workflow has one set" do
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      expect(fake_adapter).to receive(:run).with(hash_including(model: nil, effort_level: nil)).and_return(fake_result)
      allow(fake_adapter).to receive(:record_result!).and_return(fake_result)

      handler.call(prompt: "summarize")
    end

    # With no pinned model the CLI runs the account's default; the Run records
    # the model it reported, and never overwrites one that was pinned.
    it "records the model the CLI reported when nothing pinned one" do
      reported = AgentInvocation::Result.new(
        turns: 1, exit_status: 0, timed_out: false, is_error: false, outcome: "success",
        final_text: "done", session_id: nil, model: "claude-opus-4-8"
      )
      fake_adapter = instance_double(AgentProviders::Base, run: reported)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:record_result!).and_return(reported)

      handler.call(prompt: "summarize")
      expect(run.reload.model).to eq("claude-opus-4-8")

      run.update!(model: "claude-pinned")
      handler.call(prompt: "summarize")
      expect(run.reload.model).to eq("claude-pinned")
    end

    it "passes the resolved model/effort_level through to the adapter" do
      workflow.update!(model: "sonnet", effort_level: "medium")
      run.update!(model: "opus", effort_level: "high")
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      expect(fake_adapter).to receive(:run).with(hash_including(model: "opus", effort_level: "high")).and_return(fake_result)
      allow(fake_adapter).to receive(:record_result!).and_return(fake_result)

      handler.call(prompt: "summarize")
    end

    it "turns the provider's structured policy refusal into a typed non-retryable failure" do
      refusal = AgentInvocation::Result.new(
        turns: 1, exit_status: 0, timed_out: false, is_error: false, outcome: "provider_policy_refusal",
        final_text: "", session_id: nil
      )
      fake_adapter = instance_double(AgentProviders::Base, run: refusal)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:record_result!).and_return(refusal)

      expect { handler.call(prompt: "review") }
        .to raise_error(Steps::Base::StepFailed) { |error|
          expect(error.problem).to have_attributes(code: "provider_policy_refusal", retryable?: false)
        }
    end

    # Regression: an adversarial reviewer approved a change and summarized it
    # as enforcing "eviction refusal" among other "safety properties". Reading
    # that prose for refusal words failed the approved review as a
    # non-retryable provider policy refusal.
    [
      "Review submitted as approved. The code enforces eviction refusal without a verified durable copy and other safety properties.",
      "I can't assist with this request because it is disallowed by our safety policy."
    ].each do |final_text|
      it "never reads a refusal into a successful run's text (#{final_text.truncate(40)})" do
        result = AgentInvocation::Result.new(
          turns: 15, exit_status: 0, timed_out: false, is_error: false, outcome: "success",
          final_text: final_text, session_id: nil
        )
        fake_adapter = instance_double(AgentProviders::Base, run: result)
        allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
        allow(fake_adapter).to receive(:record_result!).and_return(result)

        expect(handler.call(prompt: "review")).to eq(result)
      end
    end

    it "logs MCP sidecar stderr when the agent reports sidecar startup failure" do
      result = AgentInvocation::Result.new(
        turns: nil,
        exit_status: 1,
        timed_out: false,
        is_error: true,
        outcome: "mcp_sidecar_failed",
        final_text: nil,
        session_id: nil
      )
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run).and_return(result)
      allow(fake_adapter).to receive(:record_result!).and_return(result)
      allow(McpSidecarLog).to receive(:tail).with(run.id).and_return("boot exploded")

      expect {
        handler.call(prompt: "summarize")
      }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("mcp_sidecar_failure")
      }

      log = run.job_logs.order(:sequence).last
      expect(log.kind).to eq("system")
      expect(log.chunk).to include("[mcp_sidecar_stderr]")
      expect(log.chunk).to include("boot exploded")
    end

    it "logs required MCP tool health and stderr for required-tool steps even when the provider reports success" do
      result = AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "sid-1"
      )
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run).and_return(result)
      allow(fake_adapter).to receive(:record_result!) do
        ProviderSession.create!(
          resumable: run,
          provider: "claude",
          session_id: "sid-1",
          transcript_jsonl: { type: "system", subtype: "init", session_id: "sid-1", tools: [ "Bash" ] }.to_json + "\n"
        )
        result
      end
      allow(McpSidecarLog).to receive(:tail).with(run.id).and_return("sidecar booted\n")

      handler.call(prompt: "summarize", required_mcp_tools: %w[submit_summary])

      chunks = run.job_logs.order(:sequence).pluck(:chunk)
      expect(chunks).to include(match(/\[mcp_required_health\] status=missing.*missing=submit_summary/))
      expect(chunks).to include(include("[mcp_sidecar_stderr]", "sidecar booted"))
    end

    it "fails successful agent runs when enforced required MCP tools were not called" do
      result = AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "sid-1"
      )
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run).and_return(result)
      allow(fake_adapter).to receive(:record_result!) do
        ProviderSession.create!(
          resumable: run,
          provider: "claude",
          session_id: "sid-1",
          transcript_jsonl: { type: "system", subtype: "init", session_id: "sid-1", tools: [ "Bash" ] }.to_json + "\n"
        )
        result
      end
      allow(McpSidecarLog).to receive(:tail).with(run.id).and_return("")

      expect {
        handler.call(
          prompt: "review",
          required_mcp_tools: %w[submit_review_notes],
          enforce_required_mcp_tools: true
        )
      }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("missing_required_tool_call")
        expect(error.problem.evidence).to eq(tools: [ "submit_review_notes" ])
      }

      chunks = run.job_logs.order(:sequence).pluck(:chunk)
      expect(chunks).to include(match(/\[mcp_required_health\] status=missing.*missing=submit_review_notes/))
    end

    # Regression: a Codex reviewer called its required submit tool, the
    # sidecar never answered within the agent's 120s tool timeout, and the Run
    # was failed as "didn't call" -- counted toward the repeated-missing limit
    # until the Job failed.
    it "classifies a required MCP tool that was called but failed in the sidecar as a sidecar failure" do
      result = AgentInvocation::Result.new(
        turns: 1, exit_status: 0, timed_out: false, is_error: false,
        outcome: "success", final_text: nil, session_id: "codex-thread-2"
      )
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run).and_return(result)
      allow(fake_adapter).to receive(:record_result!) do
        ProviderSession.create!(
          resumable: run, provider: "codex", session_id: "codex-thread-2",
          transcript_jsonl: { type: "unrecognized_rollout_event" }.to_json + "\n"
        )
        McpToolUsageRecorder.record_workflow_tool_call(run: run, tool_name: "submit_review_notes", tool_use_id: "call-1", tool_input: {})
        McpToolUsageRecorder.record_workflow_tool_result(
          run: run, tool_name: "submit_review_notes", tool_use_id: "call-1",
          content: "timed out awaiting tools/call after 120s", error: true
        )
        result
      end
      allow(McpSidecarLog).to receive(:tail).with(run.id).and_return("")

      expect {
        handler.call(prompt: "review", required_mcp_tools: %w[submit_review_notes], enforce_required_mcp_tools: true)
      }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("mcp_sidecar_failure")
        expect(error.problem.evidence).to eq(tools: [ "submit_review_notes" ])
      }
    end

    it "satisfies enforced required MCP tools from a completed persisted sidecar receipt when transcript parsing misses the call" do
      result = AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "codex-thread-1"
      )
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run).and_return(result)
      allow(fake_adapter).to receive(:record_result!) do
        ProviderSession.create!(
          resumable: run,
          provider: "codex",
          session_id: "codex-thread-1",
          transcript_jsonl: { type: "unrecognized_rollout_event", message: "submit_review_notes" }.to_json + "\n"
        )
        McpToolUsageRecorder.record_dispatch(
          surface: "workflow",
          tool_name: "submit_review_notes",
          tool_input: { notes: [] },
          sidecar_mode: "persistent",
          run: run,
          provider: "codex"
        ) { { ok: true } }
        result
      end
      allow(McpSidecarLog).to receive(:tail).with(run.id).and_return("")

      expect {
        handler.call(
          prompt: "review",
          required_mcp_tools: %w[submit_review_notes],
          enforce_required_mcp_tools: true
        )
      }.not_to raise_error

      chunks = run.job_logs.order(:sequence).pluck(:chunk)
      expect(chunks).to include(match(/status=ok.*called=submit_review_notes.*evidence=submit_review_notes:persisted_usage\(persistent\).*mcp_tool_called=false/))
    end

    it "does not satisfy required MCP tools with receipts for another Run or another tool" do
      other_run = Factories.run
      McpToolUsageRecorder.record_workflow_tool_call(
        run: other_run, tool_name: "submit_review_notes", tool_use_id: "other-run", tool_input: {}
      )
      McpToolUsageRecorder.record_workflow_tool_result(
        run: other_run, tool_name: "submit_review_notes", tool_use_id: "other-run", content: { ok: true }, error: false
      )
      McpToolUsageRecorder.record_workflow_tool_call(
        run: run, tool_name: "submit_summary", tool_use_id: "other-tool", tool_input: {}
      )
      McpToolUsageRecorder.record_workflow_tool_result(
        run: run, tool_name: "submit_summary", tool_use_id: "other-tool", content: { ok: true }, error: false
      )

      allow(handler.agent_adapter).to receive(:run).and_return(fake_result)
      expect {
        handler.call(prompt: "review", required_mcp_tools: %w[submit_review_notes], enforce_required_mcp_tools: true)
      }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("missing_required_tool_call")
        expect(error.problem.evidence).to include(tools: %w[submit_review_notes])
      }

      chunks = run.job_logs.order(:sequence).pluck(:chunk)
      expect(chunks).to include(match(/status=missing.*missing=submit_review_notes.*evidence=.*mcp_tool_called=false/))
    end

    # A detector that cannot read the transcript knows nothing about what the
    # agent did. Reporting everything as missing turns an unreadable
    # transcript into a failed step for work that probably succeeded.
    it "treats required tools as satisfied when the transcript cannot be inspected" do
      result = AgentInvocation::Result.new(
        turns: 1, exit_status: 0, timed_out: false, is_error: false,
        outcome: "success", final_text: nil, session_id: "sid-boom"
      )
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run).and_return(result)
      allow(fake_adapter).to receive(:record_result!) { result }
      allow(McpSidecarLog).to receive(:tail).with(run.id).and_return("")
      allow(ClaudeTranscript).to receive(:new).and_raise(JSON::ParserError, "unreadable")

      expect {
        handler.call(prompt: "review",
                     required_mcp_tools: %w[submit_review_notes],
                     enforce_required_mcp_tools: true)
      }.not_to raise_error

      chunks = run.job_logs.order(:sequence).pluck(:chunk)
      expect(chunks).to include(match(/treating required tools as satisfied/))
    end

    it "declares the adapter's unavailable-resume outcome as a retryable problem" do
      result = AgentInvocation::Result.new(
        turns: 0,
        exit_status: 1,
        timed_out: false,
        is_error: true,
        outcome: "agent_resume_unavailable",
        final_text: "boom",
        session_id: nil
      )
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run).and_return(result)
      allow(fake_adapter).to receive(:record_result!).and_return(result)

      expect {
        handler.call(prompt: "continue")
      }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("agent_resume_unavailable")
        expect(error.problem.retryable?).to be(true)
      }
    end

    it "does not read provider error text for a resume or unsupported-model problem" do
      result = AgentInvocation::Result.new(
        turns: 0, exit_status: 1, timed_out: false, is_error: true, outcome: "error",
        final_text: "No conversation found; resume session is stale; the 'x' model is not supported for this file",
        session_id: nil
      )

      allow(handler.agent_adapter).to receive(:run).and_return(result)
      expect { handler.call(prompt: "continue") }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem&.code).not_to be_in(%w[agent_resume_unavailable provider_model_unsupported])
      }
    end

    it "declares the typed prompt-too-long outcome" do
      result = AgentInvocation::Result.new(
        turns: 0, exit_status: 1, timed_out: false, is_error: true, outcome: "provider_prompt_too_long",
        final_text: nil, session_id: nil
      )

      allow(handler.agent_adapter).to receive(:run).and_return(result)
      expect { handler.call(prompt: "continue") }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("provider_prompt_too_long")
      }
    end

    it "logs required MCP tool health as ok when Codex only records completed tool_result items" do
      result = AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "codex-thread-1"
      )
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run).and_return(result)
      allow(fake_adapter).to receive(:record_result!) do
        ProviderSession.create!(
          resumable: run,
          provider: "codex",
          session_id: "codex-thread-1",
          transcript_jsonl: [
            { type: "thread.started", thread_id: "codex-thread-1" },
            {
              type: "item.completed",
              item: {
                type: "mcp_tool_call",
                server: "syrus-mcp-sidecar",
                tool_name: "submit_test_plan",
                result: { ok: true },
                call_id: "call_test_plan"
              }
            },
            { type: "turn.completed", usage: { input_tokens: 1, output_tokens: 1 } }
          ].map(&:to_json).join("\n") + "\n"
        )
        result
      end
      allow(McpSidecarLog).to receive(:tail).with(run.id).and_return("")

      handler.call(prompt: "test plan", required_mcp_tools: %w[submit_test_plan])

      chunks = run.job_logs.order(:sequence).pluck(:chunk)
      expect(chunks).to include(match(/\[mcp_required_health\] status=ok.*missing=.*called=submit_test_plan.*available_count=0.*mcp_tool_called=true/))
    end

    it "satisfies enforced required MCP tools from Codex response_item namespace and name fields" do
      result = AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "codex-thread-1"
      )
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run).and_return(result)
      allow(fake_adapter).to receive(:record_result!) do
        ProviderSession.create!(
          resumable: run,
          provider: "codex",
          session_id: "codex-thread-1",
          transcript_jsonl: [
            {
              timestamp: "2026-05-07T18:00:00Z",
              type: "session_meta",
              payload: { id: "codex-thread-1" }
            },
            {
              timestamp: "2026-05-07T18:00:01Z",
              type: "response_item",
              payload: {
                type: "function_call",
                namespace: "mcp__syrus_mcp_sidecar",
                name: "submit_review_notes",
                arguments: { notes: [ { path: "app/models/job.rb", body: "Looks good" } ] }.to_json,
                call_id: "call_review_notes"
              }
            },
            {
              timestamp: "2026-05-07T18:00:02Z",
              type: "response_item",
              payload: {
                type: "function_call_output",
                namespace: "mcp__syrus_mcp_sidecar",
                name: "submit_review_notes",
                call_id: "call_review_notes",
                output: { ok: true }
              }
            }
          ].map(&:to_json).join("\n") + "\n"
        )
        result
      end
      allow(McpSidecarLog).to receive(:tail).with(run.id).and_return("")

      handler.call(
        prompt: "review it",
        required_mcp_tools: %w[submit_review_notes],
        enforce_required_mcp_tools: true
      )

      chunks = run.job_logs.order(:sequence).pluck(:chunk)
      expect(chunks).to include(match(/\[mcp_required_health\] status=ok.*missing=.*called=submit_review_notes.*available_count=0.*mcp_tool_called=true/))
    end

    it "logs required MCP tool health as ok for Muse MCP tool calls" do
      PluginRecord.find_or_create_by!(name: "muse_agent").update!(enabled: true, default_enabled: false, disableable: true)
      result = AgentInvocation::Result.new(
        turns: 1,
        exit_status: 0,
        timed_out: false,
        is_error: false,
        outcome: "success",
        final_text: nil,
        session_id: "muse-session-1"
      )
      fake_adapter = instance_double(AgentProviders::Base)
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run).and_return(result)
      allow(fake_adapter).to receive(:record_result!) do
        ProviderSession.create!(
          resumable: run,
          provider: "muse",
          session_id: "muse-session-1",
          transcript_jsonl: [
            { record_type: "event", payload_type: "run.started", payload: { session_id: "muse-session-1" } },
            {
              record_type: "event",
              payload_type: "mcp.tool.result",
              payload: {
                server: "syrus-mcp-sidecar",
                tool: "submit_legacy_note",
                result: { ok: true },
                call_id: "call_legacy_note"
              }
            },
            { record_type: "event", payload_type: "run.terminal.completed", payload: { outcome: "success" } }
          ].map(&:to_json).join("\n") + "\n"
        )
        result
      end
      allow(McpSidecarLog).to receive(:tail).with(run.id).and_return("")

      handler.call(prompt: "legacy note", required_mcp_tools: %w[submit_legacy_note])

      chunks = run.job_logs.order(:sequence).pluck(:chunk)
      expect(chunks).to include(match(/\[mcp_required_health\] status=ok.*missing=.*called=submit_legacy_note.*available_count=0.*mcp_tool_called=true.*session_id=muse-session-1/))
    end

    it "threads disallowed_tools through to the adapter" do
      fake_adapter = instance_double(AgentProviders::Base)
      received_disallowed_tools = :not_set
      allow(handler).to receive(:agent_adapter).and_return(fake_adapter)
      allow(fake_adapter).to receive(:run) do |disallowed_tools: :not_set, **|
        received_disallowed_tools = disallowed_tools
        fake_result
      end
      allow(fake_adapter).to receive(:record_result!).and_return(fake_result)

      handler.call(prompt: "review it", disallowed_tools: %w[ReportFindings])

      expect(received_disallowed_tools).to eq(%w[ReportFindings])
    end
  end

  describe "#perform_agentic_change_step" do
    let(:fake_ws) { instance_double(WorkflowWorkspace, setup: nil, path: Rails.root) }
    let(:step_diff) { "diff --git a/foo.rb b/foo.rb\n+bar" }

    before do
      allow(handler).to receive(:workspace).and_return(fake_ws)
      allow(handler).to receive(:run_agent)
      allow(handler).to receive(:commit_agent_changes)
      allow(handler).to receive(:assert_branch_history_intact!)
      allow(handler).to receive(:diff_against_default).and_return("diff --git a/foo.rb b/foo.rb\n+bar")
      allow(handler).to receive(:diff_against_sha).and_return(step_diff)
      allow(handler).to receive(:head_sha).and_return("abc123")
      allow(handler).to receive(:persist_all_changes_diff_review_version!)
      allow(RunCheckpointPublisher).to receive(:publish!)
    end

    it "runs the shared change lifecycle and records diff metadata" do
      expect(fake_ws).to receive(:setup)
      expect(handler).to receive(:run_agent).with(hash_including(prompt: "shared prompt"))
      expect(handler).to receive(:commit_agent_changes).with("shared commit message")
      expect(handler).to receive(:assert_branch_history_intact!)

      handler.perform_agentic_change_step(
        log_message: "invoking shared path",
        commit_message: "shared commit message"
      ) do
        run.update!(prompt: "shared prompt")
      end

      expect(run.reload.agent_diff).to eq("diff --git a/foo.rb b/foo.rb\n+bar")
      expect(run.head_sha).to eq("abc123")
      expect(run.base_sha).to eq("abc123")
      expect(run.step_agent_diff).to eq(step_diff)
      expect(run.job_logs.last.chunk).to eq("invoking shared path")
    end

    it "captures base_sha before the agent runs and step_agent_diff after commit" do
      allow(handler).to receive(:head_sha).and_return("before-sha", "after-sha")
      specific_step_diff = "diff --git a/new.rb b/new.rb\n+added line"
      allow(handler).to receive(:diff_against_sha).with("before-sha").and_return(specific_step_diff)

      handler.perform_agentic_change_step(log_message: "capturing step diff", commit_message: "msg")

      run.reload
      expect(run.base_sha).to eq("before-sha")
      expect(run.head_sha).to eq("after-sha")
      expect(run.step_agent_diff).to eq(specific_step_diff)
    end

    it "when base_sha equals head_sha the step_agent_diff matches agent_diff" do
      allow(handler).to receive(:diff_against_sha).with("abc123").and_return("diff --git a/foo.rb b/foo.rb\n+bar")

      handler.perform_agentic_change_step(log_message: "same sha", commit_message: "msg")

      run.reload
      expect(run.base_sha).to eq("abc123")
      expect(run.step_agent_diff).to eq(run.agent_diff)
    end

    it "fails unchanged agent runs before recording diff metadata" do
      workflow.update!(trigger_kind: "retry")
      run.update!(trigger_kind: "retry")
      allow(handler).to receive(:diff_against_default).and_return("")

      expect {
        handler.perform_agentic_change_step(
          log_message: "invoking shared path",
          commit_message: "shared commit message"
        ) do
          run.update!(prompt: "shared prompt")
        end
      }.to raise_error(Steps::Base::NoChangesProduced)

      expect(run.reload.agent_diff).to be_nil
      expect(run.head_sha).to be_nil
      expect(run.base_sha).to be_nil
      expect(run.step_agent_diff).to be_nil
      expect(job.diff_review_versions).to be_empty
    end

    it "can require the current step to produce its own diff" do
      allow(handler).to receive(:diff_against_default).and_return("diff --git a/existing.rb b/existing.rb\n+already changed")
      allow(handler).to receive(:diff_against_sha).with("abc123").and_return("")

      expect {
        handler.perform_agentic_change_step(
          log_message: "invoking shared path",
          commit_message: "shared commit message",
          require_step_diff: true
        )
      }.to raise_error(Steps::Base::NoChangesProduced)

      expect(run.reload.agent_diff).to be_nil
      expect(run.head_sha).to be_nil
      expect(run.base_sha).to be_nil
      expect(run.step_agent_diff).to be_nil
    end
  end

  describe "#persist_diff_review_version!" do
    let(:fake_ws) { instance_double(WorkflowWorkspace, path: Rails.root, setup: nil) }
    let(:full_diff) do
      <<~DIFF
        diff --git a/app/models/widget.rb b/app/models/widget.rb
        index 1111111..2222222 100644
        --- a/app/models/widget.rb
        +++ b/app/models/widget.rb
        @@ -1 +1,2 @@
         old
        +new
      DIFF
    end

    before do
      allow(handler).to receive(:workspace).and_return(fake_ws)
      allow(handler).to receive(:diff_against_ref).with("origin/main").and_return(full_diff)
      allow(handler).to receive(:run_agent)
      allow(handler).to receive(:commit_agent_changes)
      allow(handler).to receive(:assert_branch_history_intact!)
      allow(handler).to receive(:head_sha).and_return("step-base", "branch-head", "step-base", "branch-head")
      allow(handler).to receive(:diff_against_default).and_return(full_diff)
      allow(handler).to receive(:diff_against_sha).and_return(full_diff)
      allow(RunCheckpointPublisher).to receive(:publish!)
      git = GitRunner.new
      allow(GitRunner).to receive(:new).and_return(git)
      allow(git).to receive(:run).and_call_original
      allow(git).to receive(:run).with("merge-base", "origin/main", "HEAD", chdir: Rails.root.to_s)
        .and_return("merge-base-sha\n")
    end

    it "persists one All changes version per full base and head range" do
      2.times do
        handler.perform_agentic_change_step(log_message: "repair", commit_message: "repair")
      end

      all_changes = job.diff_review_versions.where(reason: "source_diff")
      expect(all_changes.sole).to have_attributes(
        base_sha: "merge-base-sha",
        head_sha: "branch-head",
        label: "All changes",
        metadata: { "range_kind" => "all_changes" }
      )
    end
  end

  describe "#buffered_log_sink" do
    it "buffers small chunks below byte threshold without writing to DB" do
      sink, flush = handler.buffered_log_sink
      sink.call("hello ", kind: "assistant_text")
      sink.call("world",  kind: "assistant_text")
      expect(run.job_logs.count).to eq(0)
      flush.call
      expect(run.job_logs.count).to eq(1)
      expect(run.job_logs.first.chunk).to eq("hello world")
    end

    it "persists structured tool events as separate rows instead of coalescing them" do
      sink, _flush = handler.buffered_log_sink

      sink.call("● Bash(ls)", kind: "tool_call", tool_name: "Bash",
                              tool_input: { "command" => "ls" }, tool_use_id: "abc")
      sink.call("  ⎿ ok", kind: "tool_result", tool_name: "Bash",
                          tool_result_content: "ok", tool_result_error: false, tool_use_id: "abc")

      call_log, result_log = run.job_logs.order(:sequence)
      expect(call_log.tool_metadata).to eq(
        "tool_name" => "Bash",
        "tool_input" => { "command" => "ls" },
        "tool_use_id" => "abc"
      )
      expect(result_log.tool_metadata).to eq(
        "tool_name" => "Bash",
        "tool_use_id" => "abc",
        "tool_result_content" => "ok",
        "tool_result_error" => false
      )
    end

    it "waits for LOG_FLUSH_MIN_GAP before flushing byte-threshold bursts" do
      now = Time.zone.local(2026, 5, 11, 12, 0, 0)
      allow(Time).to receive(:current) { now }
      sink, _flush = handler.buffered_log_sink
      sink.call("x" * (Steps::Base::LOG_FLUSH_BYTES + 1), kind: "assistant_text")
      expect(run.job_logs.count).to eq(0)

      now += Steps::Base::LOG_FLUSH_MIN_GAP + 0.01
      sink.call("y", kind: "assistant_text")

      expect(run.job_logs.count).to eq(1)
      expect(run.job_logs.first.chunk).to eq(("x" * (Steps::Base::LOG_FLUSH_BYTES + 1)) + "y")
    end

    it "limits a 640 KB burst to one drain flush when it ends inside the minimum gap" do
      now = Time.zone.local(2026, 5, 11, 12, 0, 0)
      allow(Time).to receive(:current) { now }
      sink, flush = handler.buffered_log_sink

      40.times do |i|
        sink.call(i.to_s.rjust(4, "0") + ("x" * (16 * 1024 - 4)), kind: "assistant_text")
        now += 0.0025
      end

      expect(run.job_logs.count).to eq(0)

      flush.call

      logs = run.job_logs.order(:sequence)
      expect(logs.count).to eq(1)
      expect(logs.first.chunk.bytesize).to be > 600.kilobytes
      expect(logs.first.chunk).to start_with("0000")
      expect(logs.first.chunk).to include("0039")
    end

    it "flushes at most five times per second for sustained byte-threshold output" do
      now = Time.zone.local(2026, 5, 11, 12, 0, 0)
      allow(Time).to receive(:current) { now }
      sink, flush = handler.buffered_log_sink

      100.times do |i|
        sink.call(i.to_s.rjust(4, "0") + ("x" * (16 * 1024 - 4)), kind: "assistant_text")
        now += 0.01
      end
      flush.call

      logs = run.job_logs.order(:sequence).pluck(:chunk)
      expect(logs.count).to be <= 6 # five rate-limited flushes plus final drain
      expect(logs.join).to start_with("0000")
      expect(logs.join).to include("0099")
    end

    it "flushes immediately at LOG_FLUSH_MAX_BUF even inside the minimum gap" do
      now = Time.zone.local(2026, 5, 11, 12, 0, 0)
      allow(Time).to receive(:current) { now }
      sink, _flush = handler.buffered_log_sink

      sink.call("x" * (Steps::Base::LOG_FLUSH_MAX_BUF + 1), kind: "assistant_text")

      expect(run.job_logs.count).to eq(1)
      expect(run.job_logs.first.chunk.bytesize).to eq(Steps::Base::LOG_FLUSH_MAX_BUF + 1)
    end

    it "flushes when LOG_FLUSH_INTERVAL has elapsed since last flush" do
      # freeze_time so last_flush has usec: 0; travel() stubs via
      # .change(usec: 0) and would give elapsed < 1s if last_flush
      # has sub-second precision captured from the real clock.
      freeze_time
      sink, flush = handler.buffered_log_sink
      sink.call("line one", kind: "assistant_text")
      expect(run.job_logs.count).to eq(0)

      travel(Steps::Base::LOG_FLUSH_INTERVAL + 0.1)
      sink.call("line two", kind: "assistant_text")

      # Interval elapsed on the second call — both lines land in one row
      expect(run.job_logs.count).to eq(1)
      expect(run.job_logs.first.chunk).to include("line one")
    end

    it "flushes on kind change to keep different-kind chunks in separate rows" do
      sink, flush = handler.buffered_log_sink
      sink.call("agent text", kind: "assistant_text")
      sink.call("tool call",  kind: "tool_call")

      logs = run.job_logs.order(:sequence)
      expect(logs.count).to eq(1)
      expect(logs.first.chunk).to eq("agent text")
      expect(logs.first.kind).to eq("assistant_text")

      flush.call
      expect(run.job_logs.count).to eq(2)
      expect(run.job_logs.order(:sequence).last.chunk).to eq("tool call")
      expect(run.job_logs.order(:sequence).last.kind).to eq("tool_call")
    end

    it "drain flush writes any trailing partial buffer" do
      sink, flush = handler.buffered_log_sink
      sink.call("partial", kind: "system")
      expect(run.job_logs.count).to eq(0)
      flush.call
      expect(run.job_logs.first.chunk).to eq("partial")
      expect(run.job_logs.first.kind).to eq("system")
    end

    it "calling flush twice does not double-write" do
      sink, flush = handler.buffered_log_sink
      sink.call("data", kind: "assistant_text")
      flush.call
      flush.call
      expect(run.job_logs.count).to eq(1)
    end

    it "does not accumulate blank or whitespace-only chunks (mirrors #log contract)" do
      sink, flush = handler.buffered_log_sink
      sink.call("real", kind: "assistant_text")
      sink.call("",        kind: "assistant_text")
      sink.call("   \n\n", kind: "assistant_text")
      flush.call
      expect(run.job_logs.count).to eq(1)
      expect(run.job_logs.first.chunk).to eq("real")
    end
  end

  describe "#commit_agent_changes" do
    let(:workspace_dir) { Pathname.new(Dir.mktmpdir("syrus-commit-author")) }
    let(:fake_ws) { instance_double(WorkflowWorkspace, path: workspace_dir) }

    before do
      AppSetting.current.update!(github_app_id: 12_345, github_app_slug: "tkadauke-syrus")
      installation = Factories.installation(user: job.user, account_login: job.repository.owner)
      job.repository.update!(installation: installation)
      allow(handler).to receive(:workspace).and_return(fake_ws)

      system("git", "-C", workspace_dir.to_s, "init", "--initial-branch=main", out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "config", "user.name", "Thomas Kadauke", out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "config", "user.email", "thomas.kadauke@example.com", out: File::NULL, err: File::NULL)
      workspace_dir.join("feature.rb").write("changed\n")
    end

    after do
      FileUtils.rm_rf(workspace_dir)
    end

    it "reasserts the Syrus bot author after an agent changes local git config" do
      handler.commit_agent_changes("Agent changes")

      author_name = `git -C #{workspace_dir} log -1 --format=%an`.strip
      author_email = `git -C #{workspace_dir} log -1 --format=%ae`.strip
      committer_name = `git -C #{workspace_dir} log -1 --format=%cn`.strip
      committer_email = `git -C #{workspace_dir} log -1 --format=%ce`.strip

      expect(author_name).to eq("tkadauke-syrus[bot]")
      expect(author_email).to eq("tkadauke-syrus[bot]@users.noreply.github.com")
      expect(committer_name).to eq("tkadauke-syrus[bot]")
      expect(committer_email).to eq("tkadauke-syrus[bot]@users.noreply.github.com")
    end
  end

  describe "implementation branch history and captured diff", :ci_only do
    let(:handler) { Steps::Implement.new(run) }

    # Build a workspace that mirrors the stacked-PR clone shape: a
    # working tree with origin/<default_branch> as the only ref to
    # the upstream, and the agent branch checked out off a sibling
    # branch (no local <default_branch> ref at all). This is what
    # WorkflowWorkspace produces when `effective_base_branch` resolves
    # to a stack parent rather than master — and what
    # `git merge-base master HEAD` choked on in production.
    let(:workspace_dir) { Pathname.new(Dir.mktmpdir("syrus-history-check")) }
    let(:bare_remote) { Pathname.new(Dir.mktmpdir("syrus-history-bare")) }
    let(:workspace) { WorkflowWorkspace.new(workflow) }

    before do
      # Seed a bare remote with one commit on master.
      system("git", "-C", bare_remote.to_s, "init", "--bare", "--initial-branch=master",
             out: File::NULL, err: File::NULL)
      seed = Pathname.new(Dir.mktmpdir("syrus-history-seed"))
      system("git", "-C", seed.to_s, "init", "--initial-branch=master", out: File::NULL, err: File::NULL)
      system("git", "-C", seed.to_s, "config", "user.email", "x@x.test")
      system("git", "-C", seed.to_s, "config", "user.name", "Test")
      File.write(seed.join("README.md"), "seed\n")
      system("git", "-C", seed.to_s, "add", "README.md", out: File::NULL, err: File::NULL)
      system("git", "-C", seed.to_s, "commit", "-m", "seed", out: File::NULL, err: File::NULL)
      system("git", "-C", seed.to_s, "remote", "add", "origin", bare_remote.to_s, out: File::NULL, err: File::NULL)
      system("git", "-C", seed.to_s, "push", "-u", "origin", "master", out: File::NULL, err: File::NULL)

      # Push a sibling "stack parent" branch — what an upstream Job
      # would have left on origin.
      File.write(seed.join("parent.rb"), "parent\n")
      system("git", "-C", seed.to_s, "add", "parent.rb", out: File::NULL, err: File::NULL)
      system("git", "-C", seed.to_s, "commit", "-m", "stack parent", out: File::NULL, err: File::NULL)
      system("git", "-C", seed.to_s, "branch", "syrus/issue-198-431", out: File::NULL, err: File::NULL)
      system("git", "-C", seed.to_s, "push", "origin", "syrus/issue-198-431", out: File::NULL, err: File::NULL)
      FileUtils.rm_rf(seed)

      # Clone with --branch on the stack-parent. This produces a
      # local repo with refs/heads/syrus/issue-198-431 + a
      # refs/remotes/origin/master remote-tracking ref, but NO
      # local refs/heads/master. Exactly the production shape.
      FileUtils.rm_rf(workspace_dir)
      system("git", "clone", "--branch", "syrus/issue-198-431",
             bare_remote.to_s, workspace_dir.to_s, out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "config", "user.email", "x@x.test")
      system("git", "-C", workspace_dir.to_s, "config", "user.name", "Test")
      system("git", "-C", workspace_dir.to_s, "checkout", "-b", "syrus/issue-199-430",
             out: File::NULL, err: File::NULL)
      File.write(workspace_dir.join("feature.rb"), "feature\n")
      system("git", "-C", workspace_dir.to_s, "add", "feature.rb", out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "commit", "-m", "agent change",
             out: File::NULL, err: File::NULL)

      job.repository.update!(default_branch: "master")
      run.update!(prompt: "Implement feature")
      allow(handler).to receive(:run_agent)
      allow(RunCheckpointPublisher).to receive(:publish!)
      allow(workspace).to receive(:setup)
      allow(workspace).to receive(:path).and_return(workspace_dir)
      allow(workspace).to receive(:base_ref).and_return("origin/master")
      allow(handler).to receive(:workspace).and_return(workspace)
    end

    after do
      FileUtils.rm_rf(workspace_dir)
      FileUtils.rm_rf(bare_remote)
    end

    it "passes on a stacked-PR clone with no local master ref (Job 430 shape — was a false positive)" do
      # Sanity: confirm the workspace really has no local master ref.
      out = `git -C #{workspace_dir} branch --list master`.strip
      expect(out).to eq(""), "expected no local master ref, got: #{out.inspect}"

      expect { handler.call }.not_to raise_error
      expect(run.reload.agent_outcome).not_to eq("git_state_corrupt")
    end

    it "captures the agent diff on a stacked-PR clone with no local master ref (Job 442 shape)" do
      # Sanity: confirm the workspace really has no local master ref.
      out = `git -C #{workspace_dir} branch --list master`.strip
      expect(out).to eq(""), "expected no local master ref, got: #{out.inspect}"

      handler.call
      diff = run.reload.agent_diff

      expect(diff).to include("feature.rb")
    end

    it "captures non-ASCII paths without git C-quoting them" do
      File.write(workspace_dir.join("café.rb"), "puts 'coffee'\n")
      system("git", "-C", workspace_dir.to_s, "add", "café.rb", out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "commit", "-m", "non-ascii path",
             out: File::NULL, err: File::NULL)

      handler.call
      diff = run.reload.agent_diff

      expect(diff).to include("diff --git a/café.rb b/café.rb")
      expect(diff).not_to include("\\303\\251")
    end

    it "captures only child changes when a stacked-PR child is based on its parent branch" do
      allow(workspace).to receive(:base_ref).and_return("origin/syrus/issue-198-431")

      handler.call
      diff = run.reload.agent_diff

      expect(diff).to include("feature.rb")
      expect(diff).not_to include("parent.rb")
    end

    it "still raises AgentBrokeGitState on a genuine orphan branch" do
      system("git", "-C", workspace_dir.to_s, "checkout", "--orphan", "orphan-branch",
             out: File::NULL, err: File::NULL)
      File.write(workspace_dir.join("only.rb"), "only\n")
      system("git", "-C", workspace_dir.to_s, "add", "only.rb", out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "commit", "-m", "orphan", out: File::NULL, err: File::NULL)

      expect { handler.call }
        .to raise_error(Steps::Base::AgentBrokeGitState)
      expect(run.reload.agent_outcome).to eq("git_state_corrupt")
    end

    # Regression: a stack-child Job's base_ref is the
    # parent Job's branch, resolved fresh on every new WorkflowWorkspace
    # instance. A workspace that's reused across Runs within the same
    # Workflow is never re-fetched, so a ref that genuinely exists on origin
    # can still be absent locally (e.g. the local clone predates the parent
    # branch's latest push, or the ref was pruned). `git merge-base` reports
    # that the exact same way as a real orphan branch -- exit 128 -- so
    # without this fix it was misreported as agent-caused git corruption.
    it "self-heals and does not flag git_state_corrupt when base_ref is missing locally but still resolvable on origin" do
      system("git", "-C", workspace_dir.to_s, "update-ref", "-d",
             "refs/remotes/origin/syrus/issue-198-431", out: File::NULL, err: File::NULL)
      expect(`git -C #{workspace_dir} rev-parse --verify --quiet refs/remotes/origin/syrus/issue-198-431`.strip)
        .to eq(""), "expected the base ref to be missing locally before the self-heal"

      allow(workspace).to receive(:base_ref).and_return("origin/syrus/issue-198-431")
      allow(handler).to receive(:authenticated_git).and_yield(bare_remote.to_s)

      expect { handler.call }.not_to raise_error
      expect(run.reload.agent_outcome).not_to eq("git_state_corrupt")
      expect(`git -C #{workspace_dir} rev-parse --verify --quiet refs/remotes/origin/syrus/issue-198-431`.strip)
        .not_to eq(""), "expected the fetch-and-retry to have created the missing ref"
    end

    it "raises a distinct, retryable error (not git_state_corrupt) when base_ref still doesn't resolve after fetching" do
      allow(workspace).to receive(:base_ref).and_return("origin/syrus/does-not-exist-anywhere")
      allow(handler).to receive(:authenticated_git).and_yield(bare_remote.to_s)

      expect { handler.call }
        .to raise_error(Steps::Base::BranchHistoryBaseUnresolvable)
      expect(run.reload.agent_outcome).not_to eq("git_state_corrupt")
    end
  end

  # Regression: Steps::Summarize amends the implement commit's
  # placeholder message to the agent-authored pr_title (`git commit --amend`),
  # which replaces its SHA with a sibling sharing the same parent. Steps::PrOpen's
  # opportunistic `restore_validated_implementation_if_missing!` then asked
  # "does the workspace still contain the implement Run's recorded head_sha?" —
  # a plain ancestor check answered no (the amended commit isn't a descendant
  # of the pre-amend one), so it fetched and checked out the stale pre-amend
  # checkpoint, silently discarding the rewritten commit message and pushing
  # "Implement: ..." instead of the real PR title.
  describe "#workspace_contains_sha? and checkpoint restore", :ci_only do
    let(:workspace_dir) { Pathname.new(Dir.mktmpdir("syrus-amend-check")) }
    let(:fake_ws) { instance_double(WorkflowWorkspace, path: workspace_dir, branch_name: "syrus/issue-1-1") }

    before do
      # Mirror the real shape: the implement commit always has a parent (the
      # base branch tip the workflow cloned from) — never a repo root commit.
      system("git", "-C", workspace_dir.to_s, "init", "-q", "--initial-branch=main", out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "config", "user.email", "x@x.test")
      system("git", "-C", workspace_dir.to_s, "config", "user.name", "Test")
      File.write(workspace_dir.join("README.md"), "base\n")
      system("git", "-C", workspace_dir.to_s, "add", "README.md", out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "commit", "-q", "-m", "Base commit", out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "checkout", "-q", "-b", "syrus/issue-1-1", out: File::NULL, err: File::NULL)
      File.write(workspace_dir.join("feature.rb"), "def greet = 'hello'\n")
      system("git", "-C", workspace_dir.to_s, "add", "feature.rb", out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "commit", "-q", "-m", "Implement: JOB-1: JOB-1", out: File::NULL, err: File::NULL)
      allow(handler).to receive(:workspace).and_return(fake_ws)
    end

    after { FileUtils.rm_rf(workspace_dir) }

    it "treats a message-only amend of the expected SHA as already present" do
      expected_sha = handler.head_sha
      system("git", "-C", workspace_dir.to_s, "commit", "-q", "--amend", "-m", "Add greeting helper", out: File::NULL, err: File::NULL)

      expect(expected_sha).not_to eq(handler.head_sha)
      expect(handler.workspace_contains_sha?(expected_sha)).to be(true)
    end

    it "does not treat an unrelated commit as containing the expected SHA" do
      expected_sha = handler.head_sha
      system("git", "-C", workspace_dir.to_s, "checkout", "-q", "--orphan", "unrelated", out: File::NULL, err: File::NULL)
      File.write(workspace_dir.join("other.rb"), "other\n")
      system("git", "-C", workspace_dir.to_s, "add", "other.rb", out: File::NULL, err: File::NULL)
      system("git", "-C", workspace_dir.to_s, "commit", "-q", "-m", "unrelated", out: File::NULL, err: File::NULL)

      expect(handler.workspace_contains_sha?(expected_sha)).to be(false)
    end

    it "does not discard an amended commit message via checkpoint restore" do
      expected_sha = handler.head_sha
      system("git", "-C", workspace_dir.to_s, "commit", "-q", "--amend", "-m", "Add greeting helper", out: File::NULL, err: File::NULL)
      source_run = Factories.run(job: job, step: step, trigger_kind: "initial", head_sha: expected_sha, state: "succeeded")

      handler.restore_run_checkpoint_if_needed!(source_run, context: "pr_open")

      tip = `git -C #{workspace_dir} log -1 --format=%s`.strip
      expect(tip).to eq("Add greeting helper")
    end
  end

  # The repair step routinely runs on a different worker than the graders and
  # the collect step did, so the archived log files are not on its disk. The
  # prompt promises the agent a path, so composing it has to make that path
  # real first -- rebuilt from the durable chunk stream, not assumed present.
  describe "grader feedback in the implementation prompt" do
    let(:handler) { Steps::Implement.new(run) }

    def repair_prompt
      expect { handler.call }.to throw_symbol(:prompt_ready)
      run.reload.prompt
    end

    let(:workspace_dir) { Pathname.new(Dir.mktmpdir("syrus-grade-log-feedback")) }
    let(:grader_step) do
      Step.create!(
        workflow: workflow, kind: "grader", position: 5, iteration: 1, state: "failed",
        started_at: 2.minutes.ago, finished_at: 1.minute.ago,
        details: { "name" => "rspec", "required" => true, "command" => "bin/rspec", "exit_code" => 1 }
      )
    end

    before do
      workspace = WorkflowWorkspace.new(workflow)
      allow(workspace).to receive(:setup)
      allow(workspace).to receive(:path).and_return(workspace_dir)
      allow(handler).to receive(:workspace).and_return(workspace)
      allow(handler).to receive(:fetch_issue).and_return(OpenStruct.new(title: "Repair", body: "Restore the failing example"))
      allow(handler).to receive(:fetch_initial_issue_comments).and_return([])
      allow(handler).to receive(:main_branch_context).and_return(nil)
      allow(handler).to receive(:head_sha).and_return("a" * 40)
      allow(handler).to receive(:run_agent) { throw :prompt_ready }
      grader_run = grader_step.runs.create!(job: job, trigger_kind: "initial", state: "failed", iteration: 1)
      JobLog.create!(run: grader_run, kind: "grade_log", sequence: 0, chunk: "rspec ./spec/a_spec.rb:1 # broken\n")
      workflow.set_artifact!("iterations", [ [ { "name" => "rspec", "status" => "failed", "command" => "bin/rspec" } ] ])
      workflow.set_artifact!(GraderLogArchive::MANIFEST_ARTIFACT_KEY, {
        "1" => [ GraderLogArchive.new(step: grader_step, iteration: 1, workspace_path: workspace_dir.join("previous")).write! ]
      })
    end

    after { FileUtils.rm_rf(workspace_dir) }

    it "rebuilds the archived logs in this step's workspace" do
      relative = ".syrus/grade-logs/iteration-1/rspec.log"
      expect(workspace_dir.join(relative)).not_to exist

      repair_prompt

      expect(workspace_dir.join(relative).read).to include("rspec ./spec/a_spec.rb:1")
    end

    it "hands the agent the path it just materialized" do
      out = repair_prompt

      expect(out).to match(%r{Restore the failing example.*\.syrus/grade-logs}m)
      expect(out).to include(".syrus/grade-logs/iteration-1/rspec.log")
      expect(out).to include("complete and untruncated")
    end

    it "tells the agent when a main concern it already reported did not clear the failure" do
      repair_run = Step.create!(workflow: workflow, kind: "implement", position: 4, iteration: 1, state: "succeeded")
        .runs.create!(job: job, trigger_kind: "initial", state: "succeeded", iteration: 1)
      MainBranchHealth::ConcernReport.create!(repository: job.repository, job: job, workflow: workflow, run: repair_run, reason: "files I did not touch")

      out = repair_prompt

      expect(out).to include("You already reported a failure here as a main-branch concern")
    end

    it "still renders the feedback when materialization fails" do
      allow(GraderLogArchive).to receive(:materialize!).and_raise(Errno::EACCES)

      out = repair_prompt

      expect(out).to include(".syrus/grade-logs/iteration-1/rspec.log")
    end
  end
end
