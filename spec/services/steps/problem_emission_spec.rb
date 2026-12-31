require "rails_helper"

# Steps declare the Problem they failed with, and the layers downstream read
# that declaration instead of regex-matching their way back to it.
#
# The bug this replaces: a step raised prose, and three independent layers --
# RunFailureClassifier, LandingFailureHandler and MergeTrainFailureHandler --
# each kept their own pattern for recovering the meaning. They disagreed. Seven
# of the eleven "rebuild required" / "operator intervention required" messages
# the merge-train steps actually raise matched none of the classifier's
# patterns, and LandingFailureHandler's `\A`-anchored patterns could not match
# the RunJob path at all, because RunJob prefixes the reason with the exception
# class. A train that needed rebuilding was hard-failed instead of deferred.
RSpec.describe "Step problem emission" do
  describe "agent provider failure diagnostics" do
    let(:step_kind) { "manual" }
    let(:job) { Factories.job_with_run(step_attrs: { kind: step_kind }, run_attrs: { state: "running", prompt: "Inspect change" }) }
    let(:run) { job.runs.sole }
    let(:handler) { Steps::Manual.new(run) }

    def provider_failure(result)
      allow(handler).to receive(:workspace).and_return(prepared_step_workspace(run.step.workflow))
      allow(handler).to receive(:head_sha).and_return("base") if step_kind == "manual"
      allow_any_instance_of(AgentProviders.for(run.agent_provider)).to receive(:run).and_return(result)
      handler.call
      raise "Expected provider failure"
    rescue Steps::Base::StepFailed => error
      error
    end

    it "includes the provider's specific failure detail in the diagnostic input" do
      result = AgentInvocation::Result.new(
        turns: nil,
        exit_status: 42,
        timed_out: false,
        is_error: true,
        outcome: "process_failed",
        final_text: "Muse process ended without a terminal event: the process exited with status 42.",
        session_id: "muse-session"
      )

      error = provider_failure(result)
      CaptureRunDiagnostic.capture(run, error)

      diagnostic = run.reload.run_diagnostic
      expect(diagnostic.error_message).to include("process exited with status 42")
      expect(diagnostic.problem_evidence).to include(
        "outcome" => "process_failed",
        "final_text" => a_string_including("process exited with status 42")
      )
      expect(RunFailureClassifier.classify(run.reload).classification).to eq("provider_transient")
    end

    def failure_for(final_text, outcome: "turn_failed")
      result = AgentInvocation::Result.new(
        turns: nil, exit_status: 1, timed_out: false, is_error: true,
        outcome: outcome, final_text: final_text, session_id: "s"
      )
      provider_failure(result)
    end

    it "declares run_invocation_ended from the recorded ended-run rejection" do
      McpInvocationContext.record_rejected_after_end!(run)
      error = failure_for("unrelated terminal text")
      CaptureRunDiagnostic.capture(run, error)

      expect(error.problem.code).to eq("run_invocation_ended")
      expect(RunFailureClassifier.classify(run.reload).classification).to eq("run_invocation_ended")
    end

    it "ignores prose quoting the ended-run rejection when none was recorded" do
      error = failure_for("Mcp error: invocation token run 4242 ended at 2026-11-19 17:02:11 UTC")

      expect(error.problem.code).to eq("provider_transient")
    end

    it "declares stdin_race_failed from a stdin_not_consumed process outcome" do
      SpawnedProcess.create!(run: run, kind: "agent", command: "claude", hostname: "h", started_at: Time.current, outcome: "stdin_not_consumed")
      error = failure_for("unrelated terminal text")
      CaptureRunDiagnostic.capture(run, error)

      expect(error.problem.code).to eq("stdin_race_failed")
      expect(RunFailureClassifier.classify(run.reload).retryable).to be(true)
    end

    it "lets a specific declared outcome outrank an unconsumed stdin" do
      SpawnedProcess.create!(run: run, kind: "agent", command: "claude", hostname: "h", started_at: Time.current, outcome: "stdin_not_consumed")
      error = failure_for("unauthorized", outcome: ProviderAuthFailure::OUTCOME)

      expect(error.problem.code).to eq("provider_auth_expired")
    end

    it "ignores stdin prose when no process recorded the outcome" do
      error = failure_for("Error: Input must be provided either through stdin or as a prompt argument when using --print")

      expect(error.problem.code).to eq("provider_transient")
    end

    context "when the step requires a sidecar tool" do
      let(:step_kind) { "refresh_job_metadata" }
      let(:handler) { Steps::RefreshJobMetadata.new(run) }

      # Regression: Codex killed a cold-booting sidecar at its MCP handshake
      # deadline and reported a generic error; the step was classified as an
      # unknown application error whose remediation refused every retry.
      it "declares mcp_sidecar_failure when the agent failed before the required MCP server ever connected" do
        error = failure_for("thread/start failed", outcome: "error")
        CaptureRunDiagnostic.capture(run, error)

        expect(error.problem.code).to eq("mcp_sidecar_failure")
        classification = RunFailureClassifier.classify(run.reload)
        expect(classification.retryable).to be(true)
        expect(Problem::Kind.resolve(classification.classification).default_remediation).to eq(:retry_step)
      end

      it "keeps a generic failure generic when the agent reached the required MCP server" do
        run.mcp_tool_usages.create!(surface: "workflow", status: "completed", error: false, sidecar_mode: "stdio",
          raw_tool_name: "submit_job_metadata", tool_name: "submit_job_metadata", normalized_tool_name: "submit_job_metadata")

        expect(failure_for("thread failed", outcome: "error").problem&.code).not_to eq("mcp_sidecar_failure")
      end
    end

    it "declares neither when the terminal error is unrelated" do
      expect(failure_for("something else").problem.code).to eq("provider_transient")
    end
  end

  describe Steps::Base::StepFailed do
    it "carries no problem when the step made no claim" do
      error = described_class.new("something went wrong")

      expect(error.problem).to be_nil
    end

    it "carries the problem a raise site declares, with its evidence" do
      error = described_class.new("boom", problem_code: :merge_train_rebuild_required,
                                          evidence: { merge_train_id: 7 })

      expect(error.problem.code).to eq("merge_train_rebuild_required")
      expect(error.problem.evidence).to eq(merge_train_id: 7)
      expect(error.problem.retryable?).to be(false)
    end

    it "falls back to inference rather than raising on an unknown code" do
      error = described_class.new("boom", problem_code: :no_such_problem)

      expect(error.problem).to be_nil
    end

    it "inherits a code declared on an exception class" do
      expect(Steps::PrOpen::BranchDiverged.new("moved").problem.code).to eq("branch_diverged")
      expect(Steps::MergeTrainLand::BaseMoved.new("moved").problem.code).to eq("merge_train_rebuild_required")
      expect(Steps::Base::AgentGaveUpWaiting.new("gave up").problem.code).to eq("agent_gave_up_waiting")
    end
  end

  describe CaptureRunDiagnostic do
    let(:job) { Factories.job_with_run }
    let(:run) { job.initial_run }

    it "records the declared problem beside the raw exception" do
      error = Steps::Base::StepFailed.new("merge_train: rebase for x was not completed",
                                          problem_code: :merge_train_rebase_conflict,
                                          evidence: { branch: "syrus/issue-3" })

      described_class.capture(run, error)

      diagnostic = run.reload.run_diagnostic
      expect(diagnostic.problem_code).to eq("merge_train_rebase_conflict")
      expect(diagnostic.problem_evidence).to eq("branch" => "syrus/issue-3")
    end

    it "leaves the problem blank when the step made no claim" do
      described_class.capture(run, Steps::Base::StepFailed.new("opaque failure"))

      expect(run.reload.run_diagnostic.problem_code).to be_nil
    end

    it "does not fail the capture when the exception is not a step failure" do
      expect { described_class.capture(run, ArgumentError.new("nope")) }.not_to raise_error
      expect(run.reload.run_diagnostic.problem_code).to be_nil
    end
  end

  describe RunFailureClassifier do
    let(:job) { Factories.job_with_run }
    let(:run) { job.initial_run }

    it "prefers the step's own declaration over inferring from the message" do
      run.update!(state: "failed")
      run.create_run_diagnostic!(
        error_class: "Steps::Base::StepFailed",
        # Prose that the message-matching branches would read as git corruption.
        error_message: "merge_train_reconcile: working tree is not clean after reconciliation",
        problem_code: "merge_train_rebase_conflict"
      )

      result = described_class.classify(run.reload)

      expect(result.classification).to eq("merge_train_rebase_conflict")
      expect(result.confidence).to eq(1.0)
      expect(result.retryable).to be(false)
    end

    it "still infers from evidence when no problem was declared" do
      run.update!(state: "failed")
      run.create_run_diagnostic!(error_class: "Errno::E2BIG", error_message: "argument list too long")

      expect(described_class.classify(run.reload).classification).to eq("agent_invocation_too_large")
    end

    {
      "mcp_sidecar_failure" => "provider helper could not initialize its tool bridge",
      "missing_required_tool_call" => "review completed without the expected machine-readable submission",
      "disk_full" => "workspace write failed while materializing output",
      "agent_resume_unavailable" => "provider continuity token was stale",
      "pr_open_no_commits_between" => "publication was empty after branch preparation",
      "branch_diverged" => "publication ref changed while preparing to push"
    }.each do |code, changed_message|
      it "classifies #{code} from the declared code when prose changes" do
        run.update!(state: "failed")
        run.create_run_diagnostic!(
          error_class: "Steps::Base::StepFailed",
          error_message: changed_message,
          problem_code: code
        )

        result = described_class.classify(run.reload)

        expect(result.classification).to eq(code)
        expect(result.retryable).to eq(Problem::Kind.retryable?(code))
      end
    end
  end

  describe LandingFailureHandler do
    let(:job) { Factories.job_with_run }
    let(:run) { job.initial_run }

    before { job.update_columns(state: "landing") }

    # `landing -> approved` keeps the operator's approval so the train can be
    # rebuilt and re-picked automatically; `landing -> implemented` clears it
    # and demands manual re-approval. Getting this wrong is the user-visible
    # cost of the old regex.
    it "defers landing for a declared rebuild, through RunJob's class-prefixed reason" do
      failed_run = job.initial_run
      RunDiagnostic.create!(run: failed_run, error_class: "Steps::Base::StepFailed",
                            error_message: "merge_train_reconcile: integration branch is missing; rebuild required",
                            problem_code: "merge_train_rebuild_required")

      described_class.call(
        job: job,
        # Exactly the shape RunJob builds. The `\A`-anchored legacy patterns
        # cannot match this, which is the bug.
        reason: "Steps::Base::StepFailed: merge_train_reconcile: integration branch is missing; rebuild required",
        run: failed_run
      )

      expect(job.reload.state).to eq("approved")
    end

    it "still fails landing when nothing declared a deferrable problem" do
      failed_run = job.initial_run
      RunDiagnostic.create!(run: failed_run, error_class: "Steps::Base::StepFailed",
                            error_message: "merge_train: GitHub did not report the integration PR as merged")

      described_class.call(job: job,
                           reason: "Steps::Base::StepFailed: merge_train: GitHub did not report the integration PR as merged",
                           run: failed_run)

      expect(job.reload.state).to eq("implemented")
    end
  end

  describe AutoRetryFailureClassifier do
    let(:job) { Factories.job_with_run }
    let(:run) { job.initial_run }

    it "takes retryability from the declared problem" do
      run.update!(state: "failed")
      run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed",
                                 error_message: "merge_train_reconcile: working tree is not clean",
                                 problem_code: "merge_train_rebase_conflict")

      result = described_class.call(workflow: run.workflow)

      expect(result.classification).to eq("merge_train_rebase_conflict")
      expect(result.retryable?).to be(false)
    end

    it "declares retryable problems retryable" do
      run.update!(state: "failed")
      run.create_run_diagnostic!(error_class: "Steps::Base::AgentGaveUpWaiting",
                                 error_message: "gave up waiting",
                                 problem_code: "agent_gave_up_waiting")

      expect(described_class.call(workflow: run.workflow).retryable?).to be(true)
    end

    it "falls back to the message patterns when nothing was declared" do
      run.update!(state: "failed")
      run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed",
                                 error_message: "required graders failed: rubocop")

      expect(described_class.call(workflow: run.workflow).retryable?).to be(false)
    end

    it "keeps retryability stable when the message wording changes" do
      run.update!(state: "failed")
      run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed",
                                 error_message: "tool submission was absent after provider completion",
                                 problem_code: "missing_required_tool_call")

      result = described_class.call(workflow: run.workflow)

      expect(result.classification).to eq("missing_required_tool_call")
      expect(result).to be_retryable
    end

    it "prefers the declared Problem over legacy agent outcome names" do
      run.update!(state: "failed", agent_outcome: "mcp_sidecar_failed")
      run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed",
                                 error_message: "tool bridge startup wording changed",
                                 problem_code: "mcp_sidecar_failure")

      result = described_class.call(workflow: run.workflow)

      expect(result.classification).to eq("mcp_sidecar_failure")
      expect(result).to be_retryable
    end
  end

  # The strings above are fixtures; these call the shipping code. A step helper
  # that stops declaring its Problem fails here, which is the check the old
  # pattern list could never make of itself.
  describe "merge-train rebase failures" do
    let(:job) { Factories.job_with_run(workflow_attrs: { trigger_kind: "merge_train" }, step_attrs: { kind: "merge_train_rebase" }) }
    let(:handler) { Steps::MergeTrainRebase.new(job.runs.sole) }
    let(:train) { MergeTrain.create!(repository: job.repository, priority: "medium", base_branch: "main") }
    let(:git) { GitRunner.new }

    before do
      handler.workflow.set_artifact!("merge_train_id", train.id)
      allow(handler).to receive(:workspace).and_return(prepared_step_workspace(handler.workflow))
      allow(handler).to receive(:streaming_git).and_return(git)
      allow(GithubAuthenticatedGit).to receive(:run).and_yield("https://example.test/train.git")
      allow(git).to receive(:run).and_return("")
    end

    it "declares a rebuild when the integration branch is gone" do
      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("merge_train_rebuild_required")
        expect(error.problem.evidence).to include(context: "merge_train_rebase", rebuild_reason: "integration_branch_missing")
      }
    end

    it "declares a rebuild when the checkout is not on the integration branch" do
      train.update!(integration_branch: "syrus/train")
      allow(git).to receive(:run).with("rev-parse", "HEAD", any_args).and_return("foreign-sha")
      allow(git).to receive(:run).with("rev-parse", "--abbrev-ref", "HEAD", any_args).and_return("main")

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("merge_train_rebuild_required")
        expect(error.problem.evidence).to include(rebuild_reason: "integration_checkout_foreign",
          current_branch: "main", integration_branch: train.integration_branch)
      }
    end
  end

  # The regression that motivated all of the above: drive the assertions from
  # the messages the merge-train steps actually raise, so this cannot drift
  # apart from the code the way a hand-written pattern list did.
  describe "merge-train failures the message patterns used to miss" do
    rebuild = "merge_train_rebuild_required"
    conflict = "merge_train_rebase_conflict"

    {
      rebuild => [
        "merge_train: MergeTrain #12 is failed; rebuild required",
        "merge_train_reconcile: integration branch is missing; rebuild required",
        "merge_train_rebase: integration branch is missing; rebuild required",
        "merge_train_rebase: built integration branch syrus/train-1 at abc is unavailable; rebuild required (boom)",
        "merge_train_rebase: checkout is on main, not integration branch syrus/train-1; rebuild required"
      ],
      conflict => [
        "merge_train_reconcile: working tree is not clean after reconciliation",
        "merge_train: integration PR has merge conflicts for PR #9: conflict; operator intervention required"
      ]
    }.each do |code, messages|
      messages.each do |message|
        it "classifies #{message.truncate(60).inspect} as #{code}" do
          job = Factories.job_with_run
          run = job.initial_run
          run.update!(state: "failed")
          run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed",
                                     error_message: message, problem_code: code)

          expect(RunFailureClassifier.classify(run.reload).classification).to eq(code)
        end
      end
    end
  end
end
