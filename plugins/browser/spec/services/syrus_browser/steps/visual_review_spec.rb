require "rails_helper"

RSpec.describe SyrusBrowser::VisualReviewStep do
  it "declares retry-in-place recovery for missing visual review evidence" do
    expect(described_class.recovery_for(:review_evidence_capture_failed)).to have_attributes(
      with: :retry_step, automatic: true, session: :fresh, target: :self
    )
  end

  let(:job) { Factories.job(issue_title: "Add a dashboard banner", issue_body: "Show a banner on the dashboard.") }
  let(:workflow) { job.workflows.last }
  let(:implement_step) { workflow.steps.find_by!(kind: "implement") }
  let(:implement_run) do
    Run.create!(job: job, step: implement_step, trigger_kind: "initial", state: "succeeded")
  end
  let(:loop_id) { "visual-review-loop-1" }
  let(:review_step) do
    Step.create!(
      workflow: workflow,
      kind: "visual_review",
      position: 100,
      iteration: 1,
      loop_id: loop_id
    )
  end
  let(:run) { Run.create!(job: job, step: review_step, trigger_kind: "initial") }
  let(:handler) { described_class.new(run) }

  before do
    fake_ws = instance_double(WorkflowWorkspace, setup: true, path: Pathname.new("/tmp/workspace"), base_ref: "origin/main")
    allow(handler).to receive(:workspace).and_return(fake_ws)
    # Worker placement may also read the workflow’s own workspace.
    allow(SyrusYml).to receive(:load_repo).and_call_original
    allow(SyrusYml).to receive(:load_repo).with(Pathname.new("/tmp/workspace")).and_raise(Errno::ENOENT)
    allow(App::VisualReviewProjects).to receive(:call).and_return(
      App::VisualReviewProjects::Result.new(
        choices: [
          App::VisualReviewProjects::Choice.new(
            id: "repo",
            label: "Repository",
            path: "",
            owner_config_path: ".syrus.yml",
            seed_notes: nil,
            when_files_changed: nil
          )
        ],
        unavailable_reason: nil
      )
    )
    allow_any_instance_of(PreviewPreparation).to receive(:call).and_return({
      "project_id" => "repo",
      "commands" => [],
      "prepared_at" => Time.current.iso8601
    })
    # RuntimeSession lifecycle has focused coverage below; these examples
    # exercise the review loop without starting a real preview process.
    allow_any_instance_of(described_class).to receive(:start_runtime_sessions!)
    allow_any_instance_of(described_class).to receive(:stop_runtime_sessions!)

    # By default the cumulative `<base>...HEAD` diff is unavailable, so the
    # examples below exercise the per-step diff fallback. Examples covering
    # the cumulative diff stub `diff_against_default` themselves.
    allow_any_instance_of(described_class).to receive(:diff_against_default)
      .and_raise(GitRunner::GitError.new(%w[diff], 128, "fatal: bad revision"))

    implement_step.update!(state: "succeeded")
    implement_run.update!(
      agent_diff: "diff --git a/app/views/dashboard/show.html.erb b/app/views/dashboard/show.html.erb\n+<div class=\"banner\">New</div>\n",
      step_agent_diff: "diff --git a/app/views/dashboard/show.html.erb b/app/views/dashboard/show.html.erb\n+<div class=\"banner\">New</div>\n"
    )
  end

  describe "#parent_session_id" do
    before { handler.singleton_class.send(:public, :parent_session_id) }

    it "returns nil on iteration 1" do
      expect(handler.parent_session_id).to be_nil
    end

    it "returns the prior reviewer session on iteration 2 and never the implementer's session" do
      ProviderSession.create!(resumable: implement_run, session_id: "implementer-session", transcript_jsonl: "{}\n")

      prior_run = run
      prior_run.update!(state: "succeeded")
      review_step.update!(state: "succeeded")
      ProviderSession.create!(resumable: prior_run, session_id: "reviewer-session", transcript_jsonl: "{}\n")

      iteration_two_step = Step.create!(
        workflow: workflow,
        kind: "visual_review",
        position: 101,
        iteration: 2,
        loop_id: loop_id
      )
      iteration_two_run = Run.create!(job: job, step: iteration_two_step, trigger_kind: "initial")
      iteration_two_handler = described_class.new(iteration_two_run)
      iteration_two_handler.singleton_class.send(:public, :parent_session_id)

      expect(iteration_two_handler.parent_session_id).to eq("reviewer-session")
      expect(iteration_two_handler.parent_session_id).not_to eq("implementer-session")
    end
  end

  it "calls run_agent without using the change-step commit path" do
    expect(handler).not_to receive(:perform_agentic_change_step)
    expect(handler).to receive(:run_agent) do |prompt: nil, required_mcp_tools: nil, disallowed_tools: nil, **|
      expect(prompt).to include("submit_visual_review")
      expect(prompt).to include("diff --git a/app/views/dashboard/show.html.erb")
      expect(required_mcp_tools).to eq(%w[submit_visual_review])
      expect(disallowed_tools).to eq(%w[ReportFindings])
      workflow.set_artifact!("visual_review_iterations", [
        { "iteration" => review_step.iteration, "critique" => "Looks correct.", "verdict" => "approved" }
      ])
    end

    handler.call

    expect(run.reload.prompt).to include("Show a banner on the dashboard.")
  end

  it "keeps translated legacy browser previews on the existing preview path" do
    allow(handler).to receive(:start_runtime_sessions!).and_call_original
    expect(VisualReviewRuntimeSession).not_to receive(:new)
    expect(handler).to receive(:run_agent) do
      workflow.set_artifact!("visual_review_iterations", [
        { "iteration" => review_step.iteration, "critique" => "Looks correct.", "verdict" => "approved" }
      ])
    end

    handler.call

    expect(run.reload.runtime_sessions).to be_empty
    expect(workflow.reload.artifact("visual_review_runtime_sessions")).to eq([])
  end

  it "fails required terminal coverage and stops already-started sessions when startup fails" do
    targets = [ double(legacy_browser: false), double(legacy_browser: false) ]
    first_lifecycle = instance_double(VisualReviewRuntimeSession, start!: true, stop!: true)
    second_lifecycle = instance_double(VisualReviewRuntimeSession, stop!: true, start_required?: true)
    allow(second_lifecycle).to receive(:start!).and_raise("runtime unavailable")
    allow(handler).to receive(:visual_review_runtime_targets).and_return(targets)
    allow(handler).to receive(:start_runtime_sessions!).and_call_original
    allow(handler).to receive(:stop_runtime_sessions!).and_call_original
    allow(VisualReviewRuntimeSession).to receive(:new).and_return(first_lifecycle, second_lifecycle)

    expect(first_lifecycle).to receive(:stop!).once
    expect(second_lifecycle).to receive(:stop!).once
    # Regression: reported as review_execution_unavailable, a failed runtime
    # launch was never retried and stranded the Job and its stack for days.
    expect { handler.send(:start_runtime_sessions!) }
      .to raise_error(Steps::Base::StepFailed, /runtime unavailable/) { |error|
        expect(error.problem.code).to eq("review_evidence_capture_failed")
        expect(Problem::Kind.retryable?(error.problem.code)).to be(true)
      }
    expect(workflow.reload.artifact("visual_review_iterations")).to be_blank
    expect(workflow.artifact("visual_review_runtime_failure")).to include(
      "reason" => "runtime_session_start_failed",
      "message" => "runtime unavailable"
    )
  end

  describe "a runtime no connected worker can host" do
    let(:no_worker) do
      Syrus::Host::RuntimeWorkerUnavailable.new(
        "no connected runtime relay worker satisfies {\"os\":\"macos\",\"runtime\":\"ios_simulator\"} for ios_simulator"
      )
    end

    before do
      lifecycle = instance_double(VisualReviewRuntimeSession, stop!: true, start_required?: true)
      allow(lifecycle).to receive(:start!).and_raise(no_worker)
      allow(handler).to receive(:visual_review_runtime_targets).and_return([ double(legacy_browser: false) ])
      allow(handler).to receive(:start_runtime_sessions!).and_call_original
      allow(VisualReviewRuntimeSession).to receive(:new).and_return(lifecycle)
    end

    # Regression: a missing relay daemon failed an optional review as a
    # retryable capture failure, so every retry of the Job failed the same way.
    it "skips an optional review with a warning instead of failing it" do
      expect { handler.send(:start_runtime_sessions!) }
        .to raise_error(Steps::Base::StepSkipped, /no connected runtime relay worker/)

      expect(workflow.reload.artifact("visual_review_runtime_failure")).to include("reason" => "runtime_worker_unavailable")
      expect(workflow.artifact("visual_review_iterations").sole).to include("verdict" => "skipped")
      expect(workflow.workflow_warnings.sole).to have_attributes(kind: "review_execution_skipped")
    end

    it "fails a required review as unavailable" do
      allow(handler).to receive(:visual_review_config).and_return(double(required: true))

      expect { handler.send(:start_runtime_sessions!) }
        .to raise_error(Steps::Base::StepFailed, /visual_review review could not execute: no connected runtime relay worker/) { |error|
          expect(error.problem.code).to eq("review_execution_unavailable")
        }
    end
  end

  # Regression: a failed preview command surfaced only as "preview setup
  # failed: npm ci", without the command's output.
  it "keeps the failing preview command's output when runtime startup fails" do
    target = double(legacy_browser: false)
    lifecycle = instance_double(VisualReviewRuntimeSession, stop!: true, start_required?: true)
    error = Syrus::Host::PreviewPreparation::Error.new(
      "preview setup failed: npm ci",
      details: { "reason" => "preview_command_failed", "output_tail" => "npm ERR! lockfile out of sync" }
    )
    allow(lifecycle).to receive(:start!).and_raise(error)
    allow(handler).to receive(:visual_review_runtime_targets).and_return([ target ])
    allow(handler).to receive(:start_runtime_sessions!).and_call_original
    allow(handler).to receive(:stop_runtime_sessions!).and_call_original
    allow(VisualReviewRuntimeSession).to receive(:new).and_return(lifecycle)
    allow(handler).to receive(:log)

    expect { handler.send(:start_runtime_sessions!) }.to raise_error(Steps::Base::StepFailed)
    expect(workflow.reload.artifact("visual_review_runtime_failure")).to include("output_tail" => "npm ERR! lockfile out of sync")
    expect(handler).to have_received(:log).with(a_string_including("npm ERR! lockfile out of sync"))
  end

  describe "a preview seed that fails while the runtime starts" do
    let(:seed_tail) do
      "== 20260501235117 CreateUsers: migrating ===\n" \
        "SQLite3::SQLException: table \"users\" already exists\n" \
        "Tasks: TOP => db:prepare\n"
    end

    # The shape production raises: PreviewProcessLauncher re-raises the
    # preparation failure as a LaunchError, carrying the command's evidence.
    def launch_error(exit_status:, timed_out: false)
      qualifier = timed_out ? " (timed out)" : " (exit #{exit_status})"
      Syrus::Host::PreviewProcessLauncher::LaunchError.new(
        "preview seed failed#{qualifier}: bin/rails db:prepare db:seed",
        details: {
          "reason" => "preview_seed_failed", "phase" => "seed", "command" => "bin/rails db:prepare db:seed",
          "exit_status" => exit_status, "timed_out" => timed_out, "stopped" => false, "operator_killed" => false,
          "output_tail" => seed_tail
        }
      )
    end

    def start_runtime_failing_with(error)
      lifecycle = instance_double(VisualReviewRuntimeSession, stop!: true, start_required?: true)
      allow(lifecycle).to receive(:start!).and_raise(error)
      allow(handler).to receive(:visual_review_runtime_targets).and_return([ double(legacy_browser: false, to_h: {}) ])
      allow(handler).to receive(:start_runtime_sessions!).and_call_original
      allow(handler).to receive(:stop_runtime_sessions!).and_call_original
      allow(handler).to receive(:discard_reviewer_workspace_changes)
      allow(VisualReviewRuntimeSession).to receive(:new).and_return(lifecycle)
    end

    # Regression: a seed that exited 1 in the workspace failed the step as a
    # retryable capture failure with no output, and the retry re-implemented
    # the whole Job from scratch -- which could never fix it, because nothing
    # said what was wrong.
    it "returns a seed that exited non-zero to the implementation as a needs_work finding" do
      start_runtime_failing_with(launch_error(exit_status: 1))
      expect(handler).not_to receive(:run_agent)
      allow(ReviewFindingEvents).to receive(:record)

      expect { handler.call }.not_to raise_error

      finding = workflow.reload.artifact("visual_review_iterations").sole
      expect(finding).to include("verdict" => "needs_work", "iteration" => review_step.iteration, "run_id" => run.id)
      expect(finding["critique"]).to include(
        "`bin/rails db:prepare db:seed` exited 1",
        "table \"users\" already exists"
      )
      expect(finding["preview_command_failure"]).to include("exit_status" => 1, "phase" => "seed")
      expect(ReviewFindingEvents).to have_received(:record).with(hash_including(verdict: "needs_work", skipped: false))
      expect(review_step.reload.details["preview_preparation_failure"]).to include(
        "exit_status" => 1, "output_tail" => seed_tail
      )
      expect(workflow.artifact("visual_review_runtime_failure")).to include("exit_status" => 1, "output_tail" => seed_tail)
    end

    it "hands the finding to the next implement iteration's prompt" do
      start_runtime_failing_with(launch_error(exit_status: 1))
      allow(handler).to receive(:run_agent)

      handler.call

      prompt = Steps::Implement.new(implement_run).send(:append_review_feedback, "Do the task.")
      expect(prompt).to include("bin/rails db:prepare db:seed", "table \"users\" already exists")
    end

    it "keeps a timed-out seed a retryable capture failure and says why in the failure" do
      start_runtime_failing_with(launch_error(exit_status: nil, timed_out: true))
      expect(handler).not_to receive(:run_agent)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("review_evidence_capture_failed")
        expect(error.message).to include(
          "visual_review review could not execute: preview seed failed (timed out)",
          "table \"users\" already exists"
        )
        expect(error.evidence).to include("timed_out" => true, "output_tail" => seed_tail)
      }
      expect(workflow.reload.artifact("visual_review_iterations")).to be_blank
    end

    [ 127, 137 ].each do |status|
      it "keeps a seed that exited #{status} (missing interpreter or signal) a retryable capture failure" do
        start_runtime_failing_with(launch_error(exit_status: status))

        expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
          expect(error.problem.code).to eq("review_evidence_capture_failed")
        }
      end
    end

    def setup_launch_error(exit_status: 1, command: "GOWORK=off go build -o tmp/app .")
      Syrus::Host::PreviewProcessLauncher::LaunchError.new(
        "preview setup failed (exit #{exit_status}): #{command}",
        details: {
          "reason" => "preview_setup_failed", "phase" => "setup", "command" => command,
          "exit_status" => exit_status, "timed_out" => false, "stopped" => false, "operator_killed" => false,
          "output_tail" => "./accounts.go:124:37: invalid operation: operator ! not defined on u.Opaque\n"
        }
      )
    end

    def previous_setup_failure!(**overrides)
      review_step.update!(details: review_step.details.to_h.merge(
        "preview_preparation_failure" => {
          "phase" => "setup", "command" => "GOWORK=off go build -o tmp/app .", "exit_status" => 1,
          "timed_out" => false, "stopped" => false, "operator_killed" => false, "run_id" => run.id + 1000
        }.merge(overrides)
      ))
    end

    it "retries a setup command's first failure in place" do
      start_runtime_failing_with(setup_launch_error)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("review_evidence_capture_failed")
      }
    end

    # Regression: a preview build the change broke failed every retry the
    # same way, and each was retried in place as a capture failure, so the
    # compile error never reached an implementation that could fix it.
    it "returns a setup command that failed the same way on the previous attempt as a needs_work finding" do
      previous_setup_failure!
      start_runtime_failing_with(setup_launch_error)
      allow(ReviewFindingEvents).to receive(:record)

      expect { handler.call }.not_to raise_error

      finding = workflow.reload.artifact("visual_review_iterations").sole
      expect(finding).to include("verdict" => "needs_work", "run_id" => run.id)
      expect(finding["critique"]).to include("`GOWORK=off go build -o tmp/app .` exited 1", "not defined on u.Opaque")
    end

    it "keeps retrying a setup failure that differs from the previous attempt" do
      previous_setup_failure!(command: "npm ci")
      start_runtime_failing_with(setup_launch_error)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
        expect(error.problem.code).to eq("review_evidence_capture_failed")
      }
    end

    it "keeps retrying a repeated setup failure that timed out" do
      previous_setup_failure!(timed_out: true)
      start_runtime_failing_with(setup_launch_error)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed)
    end

    it "returns a legacy preview's failed seed as a finding instead of skipping the review" do
      allow(handler).to receive(:visual_review_runtime_targets).and_return([ double(legacy_browser: true, to_h: {}) ])
      allow_any_instance_of(PreviewPreparation).to receive(:call).and_raise(
        PreviewPreparation::Error.new("preview seed failed (exit 1): bin/rails db:prepare db:seed",
                                      details: launch_error(exit_status: 1).details)
      )
      expect(handler).not_to receive(:run_agent)
      allow(ReviewFindingEvents).to receive(:record)

      expect { handler.call }.not_to raise_error

      expect(workflow.reload.artifact("visual_review_iterations").sole).to include("verdict" => "needs_work")
      expect(workflow.workflow_warnings).to be_empty
    end
  end

  it "records optional browser-provider startup failure as failed coverage instead of a successful skip" do
    target = double(legacy_browser: false)
    lifecycle = instance_double(VisualReviewRuntimeSession, stop!: true, start_required?: false)
    allow(lifecycle).to receive(:start!).and_raise("browser unavailable")
    allow(handler).to receive(:visual_review_runtime_targets).and_return([ target ])
    allow(handler).to receive(:start_runtime_sessions!).and_call_original
    allow(handler).to receive(:stop_runtime_sessions!).and_call_original
    allow(VisualReviewRuntimeSession).to receive(:new).and_return(lifecycle)

    expect(lifecycle).to receive(:stop!).once
    expect { handler.send(:start_runtime_sessions!) }
      .to raise_error(Steps::Base::StepFailed, /browser unavailable/)
    expect(workflow.reload.artifact("visual_review_runtime_failure")).to include(
      "reason" => "runtime_session_start_failed",
      "message" => "browser unavailable"
    )
    expect(workflow.artifact("visual_review_iterations")).to be_blank
  end

  it "stops runtime sessions when prompt construction fails after startup" do
    target = App::VisualReviewRuntimeTargets::Target.new(
      name: "CLI", provider: "cli_tui", workspace_path: "/tmp/workspace",
      launch: {}, build: {}, dimensions: nil, review_notes: nil,
      when_files_changed: [], captures: [], legacy_browser: false, environment: nil
    )
    lifecycle = instance_double(VisualReviewRuntimeSession, start!: true, stop!: true)
    allow(handler).to receive(:visual_review_runtime_targets).and_return([ target ])
    allow(handler).to receive(:start_runtime_sessions!) do
      handler.instance_variable_set(:@runtime_session_lifecycles, [ lifecycle ])
    end
    allow(handler).to receive(:stop_runtime_sessions!).and_call_original
    allow(handler).to receive(:reviewer_prompt).and_raise("prompt failed")

    expect(lifecycle).to receive(:stop!).once
    expect { handler.call }.to raise_error("prompt failed")
  end

  it "adds durable manual instructions to the generated Run prompt without granting edit authority" do
    instructions = "Scroll until the file title is stuck directly below the visible app header."
    workflow.update!(trigger_kind: "manual_visual_review")
    workflow.set_artifact!("manual_visual_review_instructions", instructions)
    expect(handler).to receive(:run_agent) do |prompt:, **|
      expect(prompt).to include("Manual review instructions (reproduction and evidence capture only):")
      expect(prompt).to include(instructions)
      expect(prompt).to include("They do not authorize implementation changes")
      workflow.set_artifact!("visual_review_iterations", [
        { "iteration" => review_step.iteration, "critique" => "Captured.", "verdict" => "approved" }
      ])
    end

    handler.call

    expect(run.reload.prompt).to include(instructions)
    expect(workflow.reload.artifact("manual_visual_review_instructions")).to eq(instructions)
  end

  it "adds durable manual instructions to the Run prompt after a failed-step retry" do
    instructions = "Keep the sticky title directly below the app header."
    workflow.update_columns(trigger_kind: "manual_visual_review", state: "failed", finished_at: 1.minute.ago)
    workflow.set_artifact!("manual_visual_review_instructions", instructions)
    review_step.update_columns(state: "failed", finished_at: 1.minute.ago)
    run.update_columns(state: "failed", finished_at: 1.minute.ago)

    retry_result = RetryFailedStepEnqueuer.call(workflow: workflow, failed_step: review_step)

    expect(retry_result).to be_success
    retry_handler = described_class.new(retry_result.run)
    allow(retry_handler).to receive(:workspace).and_return(handler.send(:workspace))
    expect(retry_handler).to receive(:run_agent) do |prompt:, **|
      expect(prompt).to include(instructions)
      workflow.set_artifact!("visual_review_iterations", [
        { "iteration" => review_step.iteration, "critique" => "Captured.", "verdict" => "approved" }
      ])
    end

    retry_handler.call

    expect(retry_result.run.reload.prompt).to include(instructions)
  end

  it "prepares affected previews before invoking the reviewer" do
    preparation = instance_double(PreviewPreparation)
    allow(PreviewPreparation).to receive(:new).and_return(preparation)
    expect(preparation).to receive(:call).ordered.and_return({
      "project_id" => "repo",
      "commands" => [ "bin/seed" ],
      "prepared_at" => Time.current.iso8601
    })
    expect(handler).to receive(:run_agent).ordered do
      workflow.set_artifact!("visual_review_iterations", [
        { "iteration" => review_step.iteration, "critique" => "Looks correct.", "verdict" => "approved" }
      ])
    end
    allow(handler).to receive(:discard_reviewer_workspace_changes)

    handler.call

    expect(workflow.reload.artifact("visual_review_preview_preparations").sole).to include(
      "run_id" => run.id,
      "project_id" => "repo"
    )
  end

  it "records a visible warning when every screenshot is blocked evidence" do
    allow(handler).to receive(:run_agent) do
      workflow.set_artifact!("visual_review_iterations", [
        {
          "iteration" => review_step.iteration,
          "critique" => "The intended chat was unavailable.",
          "verdict" => "approved",
          "artifacts" => [ { "page" => { "path" => "/chats/1", "status" => 403 } } ]
        }
      ])
    end
    allow(handler).to receive(:discard_reviewer_workspace_changes)

    expect { handler.call }.to change { workflow.workflow_warnings.count }.by(1)

    expect(workflow.reload.workflow_warnings.sole).to have_attributes(
      kind: "visual_review_blocked_evidence",
      severity: "medium",
      step: review_step
    )
    expect(workflow.artifact("visual_review_blocked_evidence")).to include(
      "reason" => include("error wall"),
      "run_id" => run.id
    )
  end

  it "records a visible warning when the reviewer skips for an environment blocker" do
    allow(handler).to receive(:run_agent) do
      workflow.set_artifact!("visual_review_iterations", [
        {
          "iteration" => review_step.iteration,
          "critique" => "Blocked by missing Codex credentials.",
          "verdict" => "skipped",
          "skip_reason" => "environment_blocked",
          "artifacts" => []
        }
      ])
    end
    allow(handler).to receive(:discard_reviewer_workspace_changes)

    expect { handler.call }.to change { workflow.workflow_warnings.count }.by(1)
    expect(workflow.reload.workflow_warnings.sole.title).to include("blocked evidence")
  end

  describe "a skip after the runtime refused the reviewer's input" do
    let(:runtime_session) do
      RuntimeSession.create!(repository: job.repository, job: job, workflow: workflow, run: run,
        workspace_ref: "/tmp/workspace", provider_key: "browser", display_name: "Browser UI", state: "running")
    end

    def skip_with(critique)
      allow(handler).to receive(:run_agent) do
        workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => review_step.iteration, "step_id" => review_step.id, "run_id" => run.id,
            "critique" => critique, "verdict" => "skipped", "artifacts" => [] }
        ])
      end
      allow(handler).to receive(:discard_reviewer_workspace_changes)
    end

    # Regression: every browser input was refused, the reviewer skipped, and
    # the step succeeded -- the change landed with no visual review at all.
    it "fails the step as a retryable infrastructure failure instead of succeeding" do
      RuntimeControlLease.audit_input_rejected!(runtime_session: runtime_session, event: { tool: "browser_fill" })
      skip_with("Visual review was blocked by the runtime tooling: every input was rejected with lease_required.")

      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /refused the reviewer's input/) { |error|
        expect(error.problem.code).to eq("review_evidence_capture_failed")
        expect(Problem::Kind.retryable?(error.problem.code)).to be(true)
      }
      expect(workflow.reload.artifact("visual_review_iterations").last).to include(
        "verdict" => "skipped", "not_reviewed" => true, "not_reviewed_reason" => "runtime_input_rejected"
      )
    end

    it "keeps a legitimate skip with no refused input a successful skip" do
      runtime_session
      skip_with("The change isn't visually observable: it only touches an internal helper.")

      expect { handler.call }.not_to raise_error
      expect(workflow.reload.artifact("visual_review_iterations").last).not_to have_key("not_reviewed")
    end

    it "does not fail an approved review whose earlier input was refused and then retried" do
      RuntimeControlLease.audit_input_rejected!(runtime_session: runtime_session, event: { tool: "browser_click" })
      allow(handler).to receive(:run_agent) do
        workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => review_step.iteration, "run_id" => run.id, "critique" => "Looks correct.", "verdict" => "approved" }
        ])
      end
      allow(handler).to receive(:discard_reviewer_workspace_changes)

      expect { handler.call }.not_to raise_error
    end
  end

  it "records a structured infrastructure skip and warning without invoking the reviewer when preview preparation fails" do
    failure = PreviewPreparation::Error.new(
      "preview seed failed (timed out): bin/seed",
      details: { "reason" => "preview_seed_failed", "phase" => "seed", "timed_out" => true }
    )
    allow_any_instance_of(PreviewPreparation).to receive(:call).and_raise(failure)
    expect(handler).not_to receive(:run_agent)
    expect(ReviewFindingEvents).to receive(:record).with(
      workflow: workflow,
      step: review_step,
      run: run,
      review_kind: "visual",
      iteration: review_step.iteration,
      verdict: "skipped",
      critique: include("Visual review infrastructure could not prepare the preview"),
      skipped: true,
      skip_reason: "preview_seed_failed"
    )

    expect {
      handler.call
    }.to raise_error(Steps::Base::StepSkipped, /preview preparation unavailable/)

    expect(workflow.reload.artifact("visual_review_preview_preparation_failure")).to include(
      "reason" => "preview_seed_failed",
      "run_id" => run.id
    )
    expect(workflow.artifact("visual_review_iterations").sole).to include(
      "verdict" => "skipped",
      "critique" => include("Visual review infrastructure could not prepare the preview")
    )
    expect(workflow.workflow_warnings.sole).to have_attributes(
      kind: "review_execution_skipped",
      step: review_step,
      title: include("Visual review skipped")
    )
    expect(workflow.workflow_warnings.sole.evidence).to include(
      "review_kind" => "visual_review",
      "reason" => "preview_seed_failed",
      "run_id" => run.id,
      "step_id" => review_step.id
    )
  end

  it "fails instead of skipping when visual_review.required is true and preview preparation fails" do
    allow(SyrusYml).to receive(:load_repo).with(Pathname.new("/tmp/workspace")).and_return(
      SyrusYml::Config.new(
        prepare: nil, grade: nil, hooks: nil, adversarial_review: nil, review_notes: nil, agent_insight: nil,
        formatters: [], generated: [], deployment_stages: [], preview: nil, deploy: nil,
        delivery: nil, raw_delivery: nil, approval: nil, external_prs: nil, merge_train: nil, project: nil, targets: [], target_graph: nil, scripts: {},
        visual_review: SyrusYml::VisualReviewConfig.new(
          enabled: true, rounds: 1, when_files_changed: nil,
          seed_notes: nil, required: true
        )
      )
    )
    allow_any_instance_of(PreviewPreparation).to receive(:call).and_raise(
      PreviewPreparation::Error.new(
        "preview seed failed",
        details: { "reason" => "preview_seed_failed", "phase" => "seed" }
      )
    )
    allow(ReviewFindingEvents).to receive(:record)

    expect {
      handler.call
    }.to raise_error(Steps::Base::StepFailed, /visual_review review could not execute/)

    expect(workflow.reload.workflow_warnings).to be_empty
  end

  it "raises StepFailed when the reviewer does not submit findings" do
    allow(handler).to receive(:run_agent)

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /submit_visual_review/)
  end

  it "raises StepFailed when there is no succeeded implement diff" do
    implement_run.update!(agent_diff: nil, step_agent_diff: nil)

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /no succeeded implement diff/)
  end

  it "does not swallow a reviewer failure after a prior failed attempt, unlike AdversarialReview" do
    Run.create!(job: job, step: review_step, trigger_kind: "initial", state: "failed")
    allow(handler).to receive(:run_agent).and_raise(StandardError, "boom")

    expect { handler.call }.to raise_error(StandardError, "boom")
    expect(workflow.reload.artifact("visual_review_iterations")).to be_blank
  end

  it "falls back to the latest implement step diff when the cumulative diff is unavailable" do
    implement_run.update!(
      agent_diff: <<~DIFF,
        diff --git a/plugins/design_docs/app/frontend/components/DesignDocsSurface.tsx b/plugins/design_docs/app/frontend/components/DesignDocsSurface.tsx
        +<div>parent stack UI change</div>
        diff --git a/app/services/step_dispatcher.rb b/app/services/step_dispatcher.rb
        +dispatch_ready_siblings
      DIFF
      step_agent_diff: <<~DIFF
        diff --git a/app/services/step_dispatcher.rb b/app/services/step_dispatcher.rb
        +dispatch_ready_siblings
      DIFF
    )

    expect(handler).to receive(:run_agent) do |prompt: nil, **|
      expect(prompt).to include("diff --git a/app/services/step_dispatcher.rb")
      expect(prompt).not_to include("DesignDocsSurface")
      workflow.set_artifact!("visual_review_iterations", [
        { "iteration" => review_step.iteration, "critique" => "Not visually testable.", "verdict" => "skipped" }
      ])
    end

    handler.call
  end

  context "in a standalone manual_visual_review workflow (no implement/respond step)" do
    let(:manual_job) { Factories.job_record(issue_title: "Add a dashboard banner", issue_body: "Show a banner on the dashboard.") }
    let(:manual_workflow) do
      Workflow.create!(job: manual_job, trigger_kind: "manual_visual_review", agent_provider: "claude", chain_template: [])
    end
    let(:manual_step) { Step.create!(workflow: manual_workflow, kind: "visual_review", position: 0, iteration: 1) }
    let(:manual_run) { Run.create!(job: manual_job, step: manual_step, trigger_kind: "manual_visual_review") }
    let(:manual_handler) { described_class.new(manual_run) }

    before do
      fake_ws = instance_double(WorkflowWorkspace, setup: true, path: Pathname.new("/tmp/workspace"), base_ref: "origin/main")
      allow(manual_handler).to receive(:workspace).and_return(fake_ws)
      allow(SyrusYml).to receive(:load_repo).with(Pathname.new("/tmp/workspace")).and_raise(Errno::ENOENT)
      allow(App::VisualReviewProjects).to receive(:call).and_return(
        App::VisualReviewProjects::Result.new(
          choices: [
            App::VisualReviewProjects::Choice.new(
              id: "repo",
              label: "Repository",
              path: "",
              owner_config_path: ".syrus.yml",
              seed_notes: nil,
              when_files_changed: nil
            )
          ],
          unavailable_reason: nil
        )
      )
    end

    it "falls back to a fresh git diff against the default branch" do
      allow(manual_handler).to receive(:diff_against_default).and_return(
        "diff --git a/app/views/dashboard/show.html.erb b/app/views/dashboard/show.html.erb\n+<div class=\"banner\">New</div>\n"
      )

      expect(manual_handler).to receive(:run_agent) do |prompt: nil, **|
        expect(prompt).to include("diff --git a/app/views/dashboard/show.html.erb")
        manual_workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => manual_step.iteration, "critique" => "Looks correct.", "verdict" => "approved" }
        ])
      end

      manual_handler.call
    end

    it "raises StepFailed when the branch has no changes to review" do
      allow(manual_handler).to receive(:diff_against_default).and_return("")

      expect { manual_handler.call }.to raise_error(Steps::Base::StepFailed, /no changes to review/)
    end
  end

  context "when the implementer's test plan recommends visual review" do
    before do
      workflow.set_artifact!("test_plan", {
        "steps" => [ "Open /dashboard" ],
        "notes" => nil,
        "visual_review_recommended" => true,
        "visual_review_reason" => "Added a new banner to the dashboard header."
      })
    end

    it "passes the recommendation into the prompt as a hint" do
      expect(handler).to receive(:run_agent) do |prompt: nil, **|
        expect(prompt).to include("recommended running visual review")
        expect(prompt).to include("Added a new banner to the dashboard header.")
        expect(prompt).to include("Treat this as a hint, not a directive")
        workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => review_step.iteration, "critique" => "OK.", "verdict" => "approved" }
        ])
      end

      handler.call
    end
  end

  context "when workspace .syrus.yml has visual_review.seed_notes" do
    before do
      allow(SyrusYml).to receive(:load_repo).with(Pathname.new("/tmp/workspace")).and_return(
        SyrusYml::Config.new(
          prepare: nil, grade: nil, hooks: nil, adversarial_review: nil, review_notes: nil, agent_insight: nil,
          formatters: [], generated: [], deployment_stages: [], preview: nil, deploy: nil,
          delivery: nil, raw_delivery: nil, approval: nil, external_prs: nil, project: nil, targets: [], target_graph: nil, scripts: {}, merge_train: nil,
          visual_review: SyrusYml::VisualReviewConfig.new(
            enabled: true, rounds: 1, when_files_changed: nil,
            seed_notes: "Log in as demo@example.com / password.", required: false
          )
        )
      )
    end

    it "passes seed_notes into the prompt" do
      expect(handler).to receive(:run_agent) do |prompt: nil, **|
        expect(prompt).to include("Log in as demo@example.com / password.")
        workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => review_step.iteration, "critique" => "OK.", "verdict" => "approved" }
        ])
      end

      handler.call
    end
  end

  context "when one affected project preview is available" do
    before do
      implement_run.update!(
        agent_diff: "diff --git a/apps/web/src/App.tsx b/apps/web/src/App.tsx\n+<main>Dashboard</main>\n",
        step_agent_diff: "diff --git a/apps/web/src/App.tsx b/apps/web/src/App.tsx\n+<main>Dashboard</main>\n"
      )
      allow(App::VisualReviewProjects).to receive(:call).and_return(
        App::VisualReviewProjects::Result.new(
          choices: [
            App::VisualReviewProjects::Choice.new(
              id: "web",
              label: "Web",
              path: "apps/web",
              owner_config_path: "apps/web/.syrus.yml",
              seed_notes: "Open /dashboard as demo@example.com.",
              when_files_changed: [ "apps/web/**/*" ]
            )
          ],
          unavailable_reason: nil
        )
      )
    end

    it "passes preview project choices into the prompt and records them on the workflow" do
      expect(handler).to receive(:run_agent) do |prompt: nil, **|
        expect(prompt).to include("Affected preview projects available to this visual review")
        expect(prompt).to include("project_id: web")
        expect(prompt).to include("Call `start_preview` without project_id")
        expect(prompt).to include("Open /dashboard as demo@example.com.")
        workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => review_step.iteration, "critique" => "OK.", "verdict" => "approved" }
        ])
      end

      handler.call

      expect(workflow.reload.artifact("visual_review_preview_projects")).to eq([
        {
          "id" => "web",
          "label" => "Web",
          "path" => "apps/web",
          "owner_config_path" => "apps/web/.syrus.yml",
          "seed_notes" => "Open /dashboard as demo@example.com.",
          "when_files_changed" => [ "apps/web/**/*" ]
        }
      ])
    end
  end

  context "when multiple affected project previews are available" do
    before do
      allow(App::VisualReviewProjects).to receive(:call).and_return(
        App::VisualReviewProjects::Result.new(
          choices: [
            App::VisualReviewProjects::Choice.new(id: "web", label: "Web", path: "apps/web", owner_config_path: "apps/web/.syrus.yml", seed_notes: nil, when_files_changed: nil),
            App::VisualReviewProjects::Choice.new(id: "admin", label: "Admin", path: "apps/admin", owner_config_path: "apps/admin/.syrus.yml", seed_notes: nil, when_files_changed: nil)
          ],
          unavailable_reason: nil
        )
      )
    end

    it "tells the reviewer to select a project_id explicitly" do
      expect(handler).to receive(:run_agent) do |prompt: nil, **|
        expect(prompt).to include("project_id: web")
        expect(prompt).to include("project_id: admin")
        expect(prompt).to include("A bare `start_preview` is ambiguous")
        workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => review_step.iteration, "critique" => "OK.", "verdict" => "approved" }
        ])
      end

      handler.call
    end
  end

  context "when no affected project has a preview" do
    before do
      allow(App::VisualReviewProjects).to receive(:call).and_return(
        App::VisualReviewProjects::Result.new(choices: [], unavailable_reason: "no_affected_preview_project")
      )
    end

    it "skips clearly without invoking the agent" do
      expect(handler).not_to receive(:run_agent)
      expect(ReviewFindingEvents).to receive(:record).with(
        workflow: workflow,
        step: review_step,
        run: run,
        review_kind: "visual",
        iteration: review_step.iteration,
        verdict: "skipped",
        critique: "No affected project has a preview configured.",
        skipped: true,
        skip_reason: "no_affected_preview_project"
      )

      handler.call

      expect(workflow.reload.artifact("visual_review_preview_projects_unavailable_reason")).to eq("no_affected_preview_project")
      expect(workflow.artifact("visual_review_iterations").last).to include(
        "verdict" => "skipped",
        "critique" => "No affected project has a preview configured."
      )
    end
  end

  context "when when_files_changed is configured and no changed file matches" do
    before do
      allow(handler.send(:workspace)).to receive(:base_ref).and_return("origin/main")
      allow(SyrusYml).to receive(:load_repo).with(Pathname.new("/tmp/workspace")).and_return(
        SyrusYml::Config.new(
          prepare: nil, grade: nil, hooks: nil, adversarial_review: nil, review_notes: nil, agent_insight: nil,
          formatters: [], generated: [], deployment_stages: [], preview: nil, deploy: nil,
          delivery: nil, raw_delivery: nil, approval: nil, external_prs: nil, project: nil, targets: [], target_graph: nil, scripts: {}, merge_train: nil,
          visual_review: SyrusYml::VisualReviewConfig.new(
            enabled: true, rounds: 1, when_files_changed: [ "app/frontend/**/*" ],
            seed_notes: nil, required: false
          )
        )
      )
      allow(GitRunner).to receive(:new).and_return(instance_double(GitRunner).tap do |git|
        allow(git).to receive(:run).with("diff", "--name-only", anything, chdir: "/tmp/workspace")
                                    .and_return("app/views/dashboard/show.html.erb\n")
      end)
    end

    it "skips the agent turn and records a skipped verdict" do
      expect(App::VisualReviewProjects).not_to receive(:call)
      expect(handler).not_to receive(:run_agent)
      expect(ReviewFindingEvents).to receive(:record).with(
        workflow: workflow,
        step: review_step,
        run: run,
        review_kind: "visual",
        iteration: review_step.iteration,
        verdict: "skipped",
        critique: "No changed files matched the configured visual_review.when_files_changed patterns.",
        skipped: true,
        skip_reason: "visual_review_when_files_changed_no_match"
      )

      handler.call

      expect(workflow.reload.artifact("visual_review_iterations")).to eq([
        {
          "iteration" => review_step.iteration,
          "step_id" => review_step.id,
          "run_id" => run.id,
          "critique" => "No changed files matched the configured visual_review.when_files_changed patterns.",
          "verdict" => "skipped"
        }
      ])
    end
  end

  context "when when_files_changed is configured and a changed file matches" do
    before do
      allow(handler.send(:workspace)).to receive(:base_ref).and_return("origin/main")
      allow(SyrusYml).to receive(:load_repo).with(Pathname.new("/tmp/workspace")).and_return(
        SyrusYml::Config.new(
          prepare: nil, grade: nil, hooks: nil, adversarial_review: nil, review_notes: nil, agent_insight: nil,
          formatters: [], generated: [], deployment_stages: [], preview: nil, deploy: nil,
          delivery: nil, raw_delivery: nil, approval: nil, external_prs: nil, project: nil, targets: [], target_graph: nil, scripts: {}, merge_train: nil,
          visual_review: SyrusYml::VisualReviewConfig.new(
            enabled: true, rounds: 1, when_files_changed: [ "app/views/**/*.erb" ],
            seed_notes: nil, required: false
          )
        )
      )
      allow(GitRunner).to receive(:new).and_return(instance_double(GitRunner).tap do |git|
        allow(git).to receive(:run).with("diff", "--name-only", anything, chdir: "/tmp/workspace")
                                    .and_return("app/views/show.html.erb\n")
      end)
    end

    it "invokes the agent as normal" do
      expect(handler).to receive(:run_agent) do |prompt: nil, **|
        workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => review_step.iteration, "critique" => "OK.", "verdict" => "approved" }
        ])
      end

      handler.call
    end
  end

  context "when when_files_changed is configured for UI files but only a parent stack commit touched UI" do
    before do
      allow(SyrusYml).to receive(:load_repo).with(Pathname.new("/tmp/workspace")).and_return(
        SyrusYml::Config.new(
          prepare: nil, grade: nil, hooks: nil, adversarial_review: nil, review_notes: nil, agent_insight: nil,
          formatters: [], generated: [], deployment_stages: [], preview: nil, deploy: nil,
          delivery: nil, raw_delivery: nil, approval: nil, external_prs: nil, project: nil, targets: [], target_graph: nil, scripts: {}, merge_train: nil,
          visual_review: SyrusYml::VisualReviewConfig.new(
            enabled: true, rounds: 1,
            when_files_changed: [ "app/frontend/**/*", "plugins/**/app/frontend/**/*" ],
            seed_notes: nil, required: false
          )
        )
      )
      allow(GitRunner).to receive(:new).and_return(instance_double(GitRunner).tap do |git|
        allow(git).to receive(:run).with("diff", "--name-only", anything, chdir: "/tmp/workspace")
                                    .and_return(
                                      "plugins/design_docs/app/frontend/components/DesignDocsSurface.tsx\n" \
                                      "app/services/step_dispatcher.rb\n"
                                    )
      end)
      implement_run.update!(
        agent_diff: <<~DIFF,
          diff --git a/app/services/step_dispatcher.rb b/app/services/step_dispatcher.rb
          +dispatch_ready_siblings
        DIFF
        step_agent_diff: <<~DIFF
          diff --git a/app/services/step_dispatcher.rb b/app/services/step_dispatcher.rb
          +dispatch_ready_siblings
        DIFF
      )
    end

    it "skips visual review based on this Job's captured branch diff, not a wider workspace diff" do
      expect(handler).not_to receive(:run_agent)

      handler.call

      expect(workflow.reload.artifact("visual_review_iterations").last).to include(
        "iteration" => review_step.iteration,
        "verdict" => "skipped"
      )
    end
  end

  context "when an earlier implement changed UI and a later repair only changed docs" do
    before do
      allow(SyrusYml).to receive(:load_repo).with(Pathname.new("/tmp/workspace")).and_return(
        SyrusYml::Config.new(
          prepare: nil, grade: nil, hooks: nil, adversarial_review: nil, review_notes: nil, agent_insight: nil,
          formatters: [], generated: [], deployment_stages: [], preview: nil, deploy: nil,
          delivery: nil, raw_delivery: nil, approval: nil, external_prs: nil, project: nil, targets: [], target_graph: nil, scripts: {}, merge_train: nil,
          visual_review: SyrusYml::VisualReviewConfig.new(
            enabled: true, rounds: 1,
            when_files_changed: [ "app/frontend/**/*", "plugins/**/app/frontend/**/*" ],
            seed_notes: nil, required: false
          )
        )
      )

      repair_step = Step.create!(
        workflow: workflow,
        kind: "implement",
        position: 99,
        iteration: 2,
        state: "succeeded",
        loop_id: loop_id
      )
      Run.create!(
        job: job,
        step: repair_step,
        trigger_kind: "initial",
        state: "succeeded",
        agent_diff: <<~DIFF,
          diff --git a/plugins/global_search/app/frontend/routes/Search.tsx b/plugins/global_search/app/frontend/routes/Search.tsx
          +<SearchFilters />
          diff --git a/app/services/search_filter.rb b/app/services/search_filter.rb
          +filter semantics
        DIFF
        step_agent_diff: <<~DIFF
          diff --git a/app/services/search_filter.rb b/app/services/search_filter.rb
          +filter semantics
        DIFF
      )
    end

    let(:cumulative_diff) do
      <<~DIFF
        diff --git a/plugins/global_search/app/frontend/routes/Search.tsx b/plugins/global_search/app/frontend/routes/Search.tsx
        +<SearchFilters />
        diff --git a/app/services/search_filter.rb b/app/services/search_filter.rb
        +filter semantics
      DIFF
    end

    it "runs visual review and reviews the whole job diff, not just the last iteration" do
      allow(handler).to receive(:diff_against_default).and_return(cumulative_diff)

      expect(handler).to receive(:run_agent) do |prompt: nil, **|
        expect(prompt).to include("diff --git a/app/services/search_filter.rb")
        expect(prompt).to include("Search.tsx")
        expect(prompt).to include("Full job diff against the base branch")
        workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => review_step.iteration, "critique" => "OK.", "verdict" => "approved" }
        ])
      end

      handler.call
    end

    it "does not skip via the when_files_changed pre-filter when only an earlier iteration touched UI files" do
      allow(handler).to receive(:diff_against_default).and_return(cumulative_diff)

      expect(handler.send(:changed_files)).to include("plugins/global_search/app/frontend/routes/Search.tsx")
      expect(handler.send(:configured_changed_files_match?)).to be(true)
    end
  end

  context "when the cumulative diff is computed for a stacked job" do
    it "diffs against the job's effective base so the parent's changes are excluded" do
      fake_ws = instance_double(WorkflowWorkspace, setup: true, path: Pathname.new("/tmp/workspace"),
                                                   base_ref: "origin/parent-branch")
      allow(handler).to receive(:workspace).and_return(fake_ws)
      git = instance_double(GitRunner)
      allow(GitRunner).to receive(:new).and_return(git)
      expect(git).to receive(:run)
        .with("-c", "core.quotePath=false", "diff", "origin/parent-branch...HEAD", chdir: "/tmp/workspace")
        .and_return("diff --git a/app/views/child.html.erb b/app/views/child.html.erb\n+child\n")
      allow_any_instance_of(described_class).to receive(:diff_against_default).and_call_original

      expect(handler.send(:review_diff)).to include("child.html.erb")
    end
  end

  context "when when_files_changed includes plugin frontend globs and the diff is plugin-only" do
    before do
      allow(handler.send(:workspace)).to receive(:base_ref).and_return("origin/main")
      allow(SyrusYml).to receive(:load_repo).with(Pathname.new("/tmp/workspace")).and_return(
        SyrusYml::Config.new(
          prepare: nil, grade: nil, hooks: nil, adversarial_review: nil, review_notes: nil, agent_insight: nil,
          formatters: [], generated: [], deployment_stages: [], preview: nil, deploy: nil,
          delivery: nil, raw_delivery: nil, approval: nil, external_prs: nil, project: nil, targets: [], target_graph: nil, scripts: {}, merge_train: nil,
          visual_review: SyrusYml::VisualReviewConfig.new(
            enabled: true, rounds: 1,
            when_files_changed: [
              "app/frontend/**/*",
              "app/views/**/*",
              "plugins/**/app/frontend/**/*",
              "plugins/**/app/views/**/*"
            ],
            seed_notes: nil, required: false
          )
        )
      )
      allow(GitRunner).to receive(:new).and_return(instance_double(GitRunner).tap do |git|
        allow(git).to receive(:run).with("diff", "--name-only", anything, chdir: "/tmp/workspace")
                                    .and_return(
                                      "plugins/mysql_db_browser/app/frontend/routes/DbBrowser.tsx\n" \
                                      "plugins/mysql_db_browser/app/frontend/components/TablesPanel.tsx\n"
                                    )
      end)
      implement_run.update!(
        agent_diff: "diff --git a/plugins/mysql_db_browser/app/frontend/routes/DbBrowser.tsx b/plugins/mysql_db_browser/app/frontend/routes/DbBrowser.tsx\n+ui\n",
        step_agent_diff: "diff --git a/plugins/mysql_db_browser/app/frontend/routes/DbBrowser.tsx b/plugins/mysql_db_browser/app/frontend/routes/DbBrowser.tsx\n+ui\n"
      )
    end

    it "invokes the agent instead of skipping via the pre-filter" do
      expect(handler).to receive(:run_agent) do |prompt: nil, **|
        workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => review_step.iteration, "critique" => "OK.", "verdict" => "approved" }
        ])
      end

      handler.call
    end
  end

  context "in a pr_comment feedback workflow" do
    let(:user) { Factories.user(github_token: "ghp_test") }
    let(:repository) { Factories.repository(user: user) }
    let(:feedback_job) do
      Factories.job_record(
        user: user,
        repository: repository,
        state: "open",
        issue_title: "Feedback job",
        issue_body: "Original task body."
      )
    end
    let(:feedback_workflow) do
      Workflow.create!(
        job: feedback_job,
        trigger_kind: "pr_comment",
        agent_provider: "claude",
        chain_template: []
      )
    end
    let(:respond_step) do
      Step.create!(workflow: feedback_workflow, kind: "respond", position: 1, iteration: 1,
                   state: "succeeded", loop_id: "fb-loop-1")
    end
    let(:respond_run) do
      Run.create!(job: feedback_job, step: respond_step, trigger_kind: "pr_comment", state: "succeeded",
                  agent_diff: "diff --git a/foo.rb b/foo.rb\n+# addressed feedback\n")
    end
    let(:fb_review_step) do
      Step.create!(workflow: feedback_workflow, kind: "visual_review", position: 2, iteration: 1,
                   loop_id: "fb-loop-1")
    end
    let(:fb_run) { Run.create!(job: feedback_job, step: fb_review_step, trigger_kind: "pr_comment") }
    let(:fb_handler) { described_class.new(fb_run) }

    before do
      fake_ws = instance_double(WorkflowWorkspace, setup: true, path: Pathname.new("/tmp/workspace"))
      allow(fb_handler).to receive(:workspace).and_return(fake_ws)
      allow(SyrusYml).to receive(:load_repo).with(Pathname.new("/tmp/workspace")).and_raise(Errno::ENOENT)
      respond_run
      feedback_workflow.set_artifact!("pr_comments", [
        { "author" => "alice", "body" => "The banner looks broken on mobile.", "path" => nil, "line" => nil }
      ])
    end

    it "reads the respond step diff (fallback), not an implement diff" do
      expect(fb_handler).to receive(:run_agent) do |prompt: nil, **|
        expect(prompt).to include("addressed feedback")
        expect(prompt).to include("Full job diff against the base branch")
        feedback_workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => 1, "critique" => "Fine.", "verdict" => "approved" }
        ])
      end

      fb_handler.call
    end

    it "includes the PR feedback context and workflow kind in the prompt" do
      expect(fb_handler).to receive(:run_agent) do |prompt: nil, **|
        expect(prompt).to include("PR comment feedback workflow")
        expect(prompt).to include("alice")
        expect(prompt).to include("The banner looks broken on mobile.")
        feedback_workflow.set_artifact!("visual_review_iterations", [
          { "iteration" => 1, "critique" => "Fine.", "verdict" => "approved" }
        ])
      end

      fb_handler.call
    end
  end
end
