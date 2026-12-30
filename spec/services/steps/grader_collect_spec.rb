require "rails_helper"
require "tmpdir"

RSpec.describe Steps::GraderCollect do
  let(:job) do
    Factories.job(repository: Factories.repository(main_branch_health_enabled: true))
  end
  let(:workflow) { job.workflows.last }
  let(:loop_id) { SecureRandom.uuid }
  let(:step) do
    Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 101,
      iteration: 1,
      loop_id: loop_id
    )
  end
  let(:run) { step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: step.iteration) }
  let(:handler) { described_class.new(run) }

  around do |example|
    Dir.mktmpdir("syrus-grader-collect") do |dir|
      @ws_path = Pathname.new(dir)
      example.run
    end
  end

  before do
    Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 100,
      iteration: 1,
      loop_id: loop_id,
      state: "succeeded",
      details: {
        "name" => "tests",
        "target_label" => "//cli:grade/tests",
        "command" => "bundle exec rspec",
        "required" => true,
        "timeout_minutes" => 15,
        "prepare_targets" => [
          { "target_label" => "//cli:prepare", "commands" => [ "bundle install" ] }
        ],
        "prepare_commands" => [ "bundle install" ],
        "source_snapshot_id" => 101,
        "source_snapshot" => {
          "id" => 101,
          "source_sha" => "abc123",
          "tree_sha" => "tree456"
        },
        "target_fingerprints" => {
          "input_fingerprint" => "input-fp",
          "command_fingerprint" => "command-fp",
          "environment_fingerprint" => "env-fp",
          "metadata" => { "source_file_count" => 2 }
        },
        "duration_s" => 12.3,
        "log_path" => "logs/tests.log",
        "log_bytes" => 1234
      }
    )
    fake_ws = instance_double(WorkflowWorkspace, path: @ws_path, base_ref: "origin/main")
    git = instance_double(GitRunner, run: "abc123\n")
    allow(handler).to receive(:workspace).and_return(fake_ws)
    allow(GitRunner).to receive(:new).and_return(git)
  end

  it "records successful grader conclusions for reuse" do
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "grade-fingerprint")

    expect { handler.call }.to change(GraderConclusion, :count).by(2)

    per_grader = GraderConclusion.where(workflow: workflow, grader_name: "tests").sole
    expect(per_grader).to have_attributes(
      repository: job.repository,
      job: job,
      commit_sha: "abc123",
      grader_fingerprint: "grade-fingerprint",
      required: true,
      status: "passed"
    )

    aggregate = GraderConclusion.aggregate.where(workflow: workflow).sole
    expect(aggregate).to have_attributes(
      repository: job.repository,
      job: job,
      commit_sha: "abc123",
      grader_fingerprint: "grade-fingerprint",
      required: true,
      status: "passed"
    )
    expect(aggregate.metadata).to include("grader_names" => [ "tests" ])

    target_health = TargetHealthRecord.where(workflow: workflow, target_label: "//cli:grade/tests").sole
    expect(target_health).to have_attributes(
      repository: job.repository,
      step: per_grader.step,
      run: per_grader.run,
      project_id: "cli",
      commit_sha: "abc123",
      input_fingerprint: "input-fp",
      command_fingerprint: "command-fp",
      environment_fingerprint: "env-fp",
      status: "passed",
      duration_s: 12.3,
      log_path: "logs/tests.log",
      log_bytes: 1234
    )
    expect(target_health.artifacts).to include("log_path" => "logs/tests.log", "log_bytes" => 1234)
    expect(workflow.reload.artifact(TargetHealthRecorder::WORKFLOW_ARTIFACT_KEY)).to include(
      include(
        "target_health_record_id" => target_health.id,
        "target_label" => "//cli:grade/tests",
        "project_id" => "cli",
        "commit_sha" => "abc123",
        "status" => "passed"
      )
    )
  end

  it "does not use workflow-local source snapshot ids as input fingerprints" do
    workflow.steps.find_by!(kind: "grader").update!(
      details: {
        "name" => "tests",
        "target_label" => "//cli:grade/tests",
        "command" => "bundle exec rspec",
        "required" => true,
        "source_snapshot_id" => 202,
        "source_snapshot" => { "id" => 202 }
      }
    )

    expect { handler.call }.to change(TargetHealthRecord, :count).by(1)

    expect(TargetHealthRecord.sole.input_fingerprint).to eq("abc123")
  end

  it "records a test-runner timeout message as an ordinary failed conclusion" do
    fingerprint = "timeout-fingerprint"
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, fingerprint)
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: {
        "name" => "react-tests",
        "required" => true,
        "exit_code" => 1,
        "duration_s" => 5.0,
        "timed_out" => false,
        "output" => "Error: Test timed out in 5000ms."
      }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /required graders failed/)

    conclusions = GraderConclusion.where(workflow: workflow).pluck(:grader_name, :status).to_h
    expect(conclusions).to include(
      "react-tests" => "failed",
      GraderConclusion::AGGREGATE_NAME => "failed"
    )
    expect(GraderConclusionCache.successful?(
      repository: job.repository,
      commit_sha: "abc123",
      grader_fingerprint: fingerprint
    )).to be(false)
  end

  it "passes when only optional graders fail" do
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: { "name" => "lint", "required" => false, "exit_code" => 1 }
    )

    expect { handler.call }.not_to raise_error

    iteration = workflow.reload.artifact("iterations").first
    expect(iteration).to include(
      include("name" => "lint", "required" => false, "status" => "failed")
    )
  end

  it "fails collection when any required grader fails" do
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "command" => "bundle exec rspec", "exit_code" => 1 }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")

    expect(workflow.reload.artifact("iterations").first).to include(
      include("name" => "rspec", "command" => "bundle exec rspec", "status" => "failed")
    )
  end

  it "accepts an exact-evidence override without recording reusable passing conclusions" do
    grader = workflow.steps.find_by!(kind: "grader")
    grader.update!(
      state: "failed",
      details: grader.details.merge(
        "name" => "rspec", "target_label" => "//:grade/rspec", "required" => true,
        "technically_overridable" => true, "command" => "bin/rspec", "exit_code" => 1,
        "output" => "1 example, 1 failure"
      )
    )
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "grade-plan-v1")
    required_plan = [ {
      "grader_key" => "//:grade/rspec",
      "command_fingerprint" => grader.details.dig("target_fingerprints", "command_fingerprint"),
      "required" => true
    } ]
    result = WorkflowOutcomeOverrides::GraderResult.new(
      workflow:, grader_step: grader, candidate_head_sha: "abc123", candidate_tree_sha: "abc123",
      candidate_base_sha: "abc123", grader_plan_digest: "grade-plan-v1", required_grader_plan: required_plan
    )
    override = WorkflowOutcomeOverride.record!(
      gate_failure: result.failure, job:, workflow:, step: grader, actor: Factories.user,
      gate_kind: result.gate_kind, gate_identity: result.gate_identity,
      candidate_head_sha: "abc123", candidate_tree_sha: "abc123", candidate_base_sha: "abc123",
      plan_version: result.plan_version, evidence_digest: result.evidence_digest,
      channel: "ui", reason: "Confirmed false positive", permission_decision: { "state" => "allow" }
    )

    expect { handler.call }.not_to raise_error

    expect(grader.reload).to be_failed
    expect(grader.details.dig("outcome_override", "id")).to eq(override.id)
    expect(GraderConclusion.where(workflow:, status: "passed")).to be_empty
    expect(override.reload).to be_consumed
  end

  it "keeps an exact-evidence override accepted when the collector reruns for another overridden grader" do
    # Regression: two required graders fail and the operator overrides them one
    # at a time. The first rerun must leave its override unconsumed because the
    # second failure still blocks the gate; once both exact overrides exist,
    # the gate consumes both atomically from the collector's perspective.
    first = workflow.steps.find_by!(kind: "grader")
    first.update!(state: "failed", details: first.details.merge(
      "name" => "rspec", "target_label" => "//:grade/rspec", "required" => true,
      "technically_overridable" => true, "command" => "bin/rspec", "exit_code" => 1,
      "output" => "1 example, 1 failure"
    ))
    second = Step.create!(workflow:, kind: "grader", position: 99, iteration: 1, loop_id:, state: "failed",
      details: first.details.merge(
        "name" => "lint", "target_label" => "//:grade/lint", "command" => "bin/lint",
        "output" => "1 offense"
      ))
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "grade-plan-v1")
    required_plan = [ first, second ].map do |grader|
      { "grader_key" => grader.details["target_label"],
        "command_fingerprint" => grader.details.dig("target_fingerprints", "command_fingerprint"),
        "required" => true }
    end.sort_by { |entry| entry["grader_key"] }
    record_override = lambda do |grader|
      result = WorkflowOutcomeOverrides::GraderResult.new(
        workflow:, grader_step: grader, candidate_head_sha: "abc123", candidate_tree_sha: "abc123",
        candidate_base_sha: "abc123", grader_plan_digest: "grade-plan-v1", required_grader_plan: required_plan
      )
      WorkflowOutcomeOverride.record!(
        gate_failure: result.failure, job:, workflow:, step: grader, actor: Factories.user,
        gate_kind: result.gate_kind, gate_identity: result.gate_identity,
        candidate_head_sha: "abc123", candidate_tree_sha: "abc123", candidate_base_sha: "abc123",
        plan_version: result.plan_version, evidence_digest: result.evidence_digest,
        channel: "ui", reason: "Confirmed false positive", permission_decision: { "state" => "allow" }
      )
    end

    first_override = record_override.call(first)
    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: lint, rspec")
    expect(first_override.reload).not_to be_consumed

    record_override.call(second.reload)
    rerun = step.runs.create!(job:, trigger_kind: workflow.trigger_kind, state: "running", iteration: step.iteration)
    rerun_handler = described_class.new(rerun)
    allow(rerun_handler).to receive(:workspace).and_return(instance_double(WorkflowWorkspace, path: @ws_path, base_ref: "origin/main"))

    expect { rerun_handler.call }.not_to raise_error
    expect(first_override.reload).to be_consumed
    expect(first_override.invalidation_cause).to be_nil
  end

  it "does not allow a covered CI repair through when another required grader has an infrastructure failure" do
    workflow.update_columns(trigger_kind: "ci_failure")
    workflow.set_artifact!("head_sha", "original123")
    workflow.set_artifact!("failed_checks", [ { "name" => "react" } ])
    workflow.set_artifact!(Steps::GraderFanout::CARRIED_FORWARD_ARTIFACT_KEY, [
      { "name" => "frontend-tests", "target_label" => "//:grade/frontend-tests", "ci_checks" => [ "react" ], "required" => true }
    ])
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: {
        "name" => "e2e", "required" => true, "exit_code" => 1,
        "base_retry_result" => { "ran" => true, "inherited" => true, "base_sha" => "base123" }
      }
    )
    grader_run = workflow.steps.find_by!(kind: "grader").runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, state: "failed"
    )
    grader_run.create_run_failure_classification!(
      classification: "worker_died",
      confidence: 0.95,
      retryable: true,
      reason: "The grader worker disappeared.",
      classified_at: Time.current
    )
    expect { handler.call }.to raise_error(
      Steps::Base::StepFailed,
      "required graders failed due to infrastructure: e2e"
    )

    expect(workflow.reload.artifact("ci_repair_covered_checks")).to be_nil
    expect(workflow.artifact("ci_repair_advisory_grader_failures")).to be_nil
  end

  it "records CI-repair coverage only on the ordinary all-green path" do
    workflow.update_columns(trigger_kind: "ci_failure")
    workflow.set_artifact!("head_sha", "original123")
    workflow.set_artifact!("failed_checks", [ { "name" => "react" } ])
    workflow.steps.find_by!(kind: "grader").update!(
      details: workflow.steps.find_by!(kind: "grader").details.merge(
        "name" => "frontend-tests", "ci_checks" => [ "react" ], "required" => true
      )
    )
    allow(handler).to receive(:commits_ahead_of_original_ci_head?).and_return(true)

    expect { handler.call }.not_to raise_error

    expect(workflow.reload.artifact("ci_repair_covered_checks")).to include(
      "original_head_sha" => "original123",
      "repaired_head_sha" => "abc123",
      "mappings" => [ include("check_name" => "react", "grader_names" => [ "frontend-tests" ], "passed" => true) ]
    )
    expect(workflow.artifact("ci_repair_advisory_grader_failures")).to be_nil
  end

  # A grader run that died before producing any result -- a database lock
  # wait while dispatching after it, say -- carries only the run-level
  # "timeout" classification. Reading it as a test failure sent a merge train
  # into a landing-fix cycle with nothing to fix.
  # A worker losing its connection to GitHub while fetching the source
  # snapshot fails every grader that fetched in that window, before any test
  # ran. Read as test failures, they sent a merge train into a landing-fix
  # cycle with nothing to fix.
  it "treats a grader whose source fetch hit a transient transport failure as an infrastructure failure" do
    grader = workflow.steps.find_by!(kind: "grader")
    grader.update!(state: "failed", details: { "name" => "plugins-ios-rspec-ci", "required" => true })
    grader_run = grader.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_run.create_run_failure_classification!(
      classification: "git_transport_transient", confidence: 0.9, retryable: true,
      reason: "The Git remote was temporarily unreachable.", classified_at: Time.current
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed due to infrastructure: plugins-ios-rspec-ci") { |error|
      expect(error.problem&.code).to eq("git_transport_transient")
    }
  end

  it "treats a grader whose run only timed out, with no test result, as an infrastructure failure" do
    grader = workflow.steps.find_by!(kind: "grader")
    grader.update!(state: "failed", details: { "name" => "plugins-alerts-rspec-ci", "required" => true })
    grader_run = grader.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_run.create_run_failure_classification!(
      classification: "timeout", confidence: 0.9, retryable: true,
      reason: "The run failed because an operation timed out.", classified_at: Time.current
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed due to infrastructure: plugins-alerts-rspec-ci") { |error|
      expect(error.problem&.code).to eq("timeout")
    }
  end

  it "does not allow a committed CI repair through while its covering grader is still red" do
    workflow.update_columns(trigger_kind: "ci_failure")
    workflow.set_artifact!("head_sha", "original123")
    workflow.set_artifact!("failed_checks", [ { "name" => "react" } ])
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: { "name" => "react-ci", "ci_checks" => [ "react" ], "required" => true, "exit_code" => 1 }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: react-ci")
    expect(workflow.reload.artifact("ci_repair_covered_checks")).to be_nil
  end

  it "does not allow passing covering graders to bypass failures when there is no commit after the original head" do
    workflow.update_columns(trigger_kind: "ci_failure")
    workflow.set_artifact!("head_sha", "abc123")
    workflow.set_artifact!("failed_checks", [ { "name" => "react" } ])
    workflow.steps.find_by!(kind: "grader").update!(
      details: { "name" => "react-ci", "ci_checks" => [ "react" ], "required" => true }
    )
    Step.create!(
      workflow: workflow, kind: "grader", position: 100, iteration: 1, loop_id: loop_id, state: "failed",
      details: { "name" => "e2e", "required" => true, "exit_code" => 1 }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: e2e")
    expect(workflow.reload.artifact("ci_repair_covered_checks")).to be_nil
  end

  # Regression: a rebuilt merge train restarted its repair loop at iteration
  # 1, but the previous loop's all-green iteration 3 stayed last in the
  # rollup, so landing_fix read the stale entry as the current verdict and
  # made no change while the same shards kept failing.
  describe "iteration rollup across repair loops" do
    let(:stale_green) { [ { "name" => "rspec-ci-1-of-8", "required" => true, "status" => "passed" } ] }

    before do
      workflow.steps.find_by!(kind: "grader").update!(
        iteration: 1, state: "failed",
        details: { "name" => "rspec-ci-1-of-8", "required" => true, "exit_code" => 1, "output" => "1 failure" }
      )
    end

    it "drops rounds past the current one so the newest entry is this round" do
      workflow.set_artifact!("iterations", [ stale_green, stale_green, stale_green ])

      expect { handler.call }.to raise_error(Steps::Base::StepFailed)

      iterations = workflow.reload.artifact("iterations")
      expect(iterations.size).to eq(1)
      expect(iterations.last).to contain_exactly(include("name" => "rspec-ci-1-of-8", "status" => "failed"))
    end

    it "starts a fresh history when a new repair loop takes over" do
      loop_steps = workflow.steps.where(id: [ step.id, workflow.steps.find_by!(kind: "grader").id ])
      loop_steps.update_all(loop_id: "rebuilt-loop")
      step.reload
      workflow.set_artifact!("iterations", [ stale_green, stale_green ])
      workflow.set_artifact!(described_class::ITERATIONS_LOOP_ARTIFACT_KEY, "earlier-loop")
      step.update!(iteration: 2)
      run.update!(iteration: 2)
      workflow.steps.find_by!(kind: "grader").update!(iteration: 2)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed)

      iterations = workflow.reload.artifact("iterations")
      expect(iterations.compact.size).to eq(1)
      expect(iterations.last).to contain_exactly(include("status" => "failed"))
      expect(workflow.artifact(described_class::ITERATIONS_LOOP_ARTIFACT_KEY)).to eq("rebuilt-loop")
    end
  end

  it "marks a failed grader iteration that repeats the previous result" do
    workflow.set_artifact!("iterations", [
      [
        {
          "name" => "rspec",
          "required" => true,
          "status" => "failed",
          "command" => "bundle exec rspec",
          "exit_code" => 1,
          "output" => "27 failures"
        }
      ]
    ])
    step.update!(iteration: 2)
    run.update!(iteration: 2)
    workflow.steps.find_by!(kind: "grader").update!(
      iteration: 2,
      state: "failed",
      details: {
        "name" => "rspec",
        "required" => true,
        "command" => "bundle exec rspec",
        "exit_code" => 1,
        "output" => "27 failures"
      }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")

    expect(step.reload.details.fetch("repeated_previous_grader_result")).to include(
      "iteration" => 2,
      "previous_iteration" => 1,
      "failed_graders" => [ "rspec" ],
      "signature_digest" => a_string_matching(/\A\h{64}\z/)
    )
    # Regression: the whole signature, every failed grader's output, was
    # stored here and grew rows past MySQL's sort buffer.
    expect(step.details["repeated_previous_grader_result"]).not_to have_key("signature")
    expect(workflow.reload.artifact("repeated_grader_results")).to contain_exactly(
      include("iteration" => 2, "previous_iteration" => 1)
    )
  end

  it "does not mark a failed grader iteration as repeated when the result changes" do
    workflow.set_artifact!("iterations", [
      [
        {
          "name" => "rspec",
          "required" => true,
          "status" => "failed",
          "command" => "bundle exec rspec",
          "exit_code" => 1,
          "output" => "27 failures"
        }
      ]
    ])
    step.update!(iteration: 2)
    run.update!(iteration: 2)
    workflow.steps.find_by!(kind: "grader").update!(
      iteration: 2,
      state: "failed",
      details: {
        "name" => "rspec",
        "required" => true,
        "command" => "bundle exec rspec",
        "exit_code" => 1,
        "output" => "12 failures"
      }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")

    expect(step.reload.details).not_to have_key("repeated_previous_grader_result")
    expect(workflow.reload.artifact("repeated_grader_results")).to be_nil
  end

  it "fails collection when a required grader was cancelled" do
    workflow.steps.find_by!(kind: "grader").update!(
      state: "cancelled",
      details: { "name" => "rspec", "required" => true, "command" => "bundle exec rspec" }
    )

    expect { handler.call }.to raise_error(
      Steps::Base::StepFailed,
      "required graders failed due to infrastructure: rspec"
    )

    expect(step.reload.details).to include(
      Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true
    )
    expect(workflow.reload.artifact("iterations").first).to include(
      include("name" => "rspec", "required" => true, "status" => "failed")
    )
  end

  # Rung 0 records what it decided even when nothing acts on it, so the
  # escalations-per-landing metric has something to count.
  it "records the rung-0 verdict alongside the failure" do
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "exit_code" => 1 }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed)

    expect(workflow.reload.artifact("rung_zero_adjudication")).to include(
      "verdict" => "inconclusive", "reason" => "no_adjudicator_decided"
    )
  end

  it "passes allow-inherited grader failures that match broken-main grader evidence" do
    job.repository.update!(ci_health: "healthy", grader_health: "broken", last_health_checked_sha: "main123")
    base_workflow = Workflow.create!(job: job, trigger_kind: "main_grader")
    base_step = Step.create!(
      workflow: base_workflow,
      kind: "grader",
      position: 1,
      state: "failed",
      details: { "name" => "rspec", "output" => "same build failure" }
    )
    base_run = base_step.runs.create!(job: job, trigger_kind: "main_grader", state: "failed")
    GraderConclusion.create!(
      repository: job.repository,
      job: job,
      workflow: base_workflow,
      step: base_step,
      run: base_run,
      commit_sha: "main123",
      grader_fingerprint: "base-fp",
      grader_name: "rspec",
      required: true,
      status: "failed",
      checked_at: Time.current
    )
    MainBranchHealth::HealthCheck.record_grader_workflow(
      repository: job.repository,
      sha: "main123",
      grader_health: "broken",
      grader_failed_names: [ "rspec" ]
    )
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "failures" => "allow_inherited", "exit_code" => 1, "output" => "same build failure" }
    )

    expect { handler.call }.not_to raise_error

    artifact = workflow.reload.artifact("inherited_main_branch_grader_failure")
    expect(artifact).to include(
      "failed_names" => [ "rspec" ],
      "evidence" => include("sha" => "main123", "failed_names" => [ "rspec" ])
    )
    expect(artifact["classifications"].first).to include(
      "failures" => "allow_inherited",
      "reason" => "output_fingerprint_matches_base"
    )
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include("treating as inherited: rspec")
  end

  it "does not pass strict grader failures even when main has the same failed grader" do
    job.repository.update!(ci_health: "healthy", grader_health: "broken", last_health_checked_sha: "main123")
    MainBranchHealth::HealthCheck.record_grader_workflow(
      repository: job.repository,
      sha: "main123",
      grader_health: "broken",
      grader_failed_names: [ "eager-load" ]
    )
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: { "name" => "eager-load", "required" => true, "failures" => "strict", "exit_code" => 1 }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: eager-load")
  end

  it "does not pass new grader failures that are absent from broken-main evidence" do
    job.repository.update!(ci_health: "healthy", grader_health: "broken", last_health_checked_sha: "main123")
    MainBranchHealth::HealthCheck.record_grader_workflow(
      repository: job.repository,
      sha: "main123",
      grader_health: "broken",
      grader_failed_names: [ "eslint" ]
    )
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "failures" => "allow_inherited", "exit_code" => 1 }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")
  end

  it "dismisses a required grader failure whose only failing tests are confirmed flaky" do
    job.repository.update!(known_flaky_failure_dismissal_enabled: true)
    grader_step = workflow.steps.find_by!(kind: "grader")
    grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_step.update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "exit_code" => 1 }
    )
    provider = Class.new do
      def self.failed_test_cases(run:, grader_name:)
        [ {
          "suite_name" => "spec/services/steps/preflight_grader_fanout_spec.rb",
          "name" => "makes every preflight grader ready",
          "failure_message" => "expected ready"
        } ]
      end

      def self.flakiness_score(repository:, suite_name:, name:)
        { score: 0.3, failed_count: 3, total_count: 10, flaky: true, same_code_flip: true }
      end

      def self.historical_failure_signatures(repository:, suite_name:, name:, exclude_workflow: nil)
        [ "expected ready" ]
      end

      def self.grader_failure_explained_by_tests?(**) = true
    end
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])

    expect { handler.call }.not_to raise_error

    artifact = workflow.reload.artifact("known_flaky_grader_failure")
    expect(artifact).to include(
      "grader_step_ids" => [ grader_step.id ],
      "grader_names" => [ "rspec" ],
      "tests" => [
        include(
          "suite_name" => "spec/services/steps/preflight_grader_fanout_spec.rb",
          "name" => "makes every preflight grader ready",
          "confirmed_flaky" => true
        )
      ]
    )
    expect(grader_step.reload.details.fetch("accepted_failure")).to include(
      "adjudicator" => Adjudicators::KnownFlakyFailure.name
    )
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include("treating as known-flaky:")
  end

  # Regression: a dismissed failure passed the collect but recorded no landing
  # evidence, so the merge-train land gate found only an older manifest,
  # refused the train as "moved after grading" and ejected it.
  it "records landing evidence for the head when it dismisses a confirmed-flaky failure" do
    job.repository.update!(known_flaky_failure_dismissal_enabled: true)
    grader_step = workflow.steps.find_by!(kind: "grader")
    grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_step.update!(
      state: "failed",
      details: grader_step.details.merge("name" => "rspec", "exit_code" => 1)
    )
    provider = Class.new do
      def self.failed_test_cases(run:, grader_name:)
        [ { "suite_name" => "spec/flaky_spec.rb", "name" => "is flaky", "failure_message" => "expected ready" } ]
      end

      def self.flakiness_score(repository:, suite_name:, name:)
        { score: 0.3, failed_count: 3, total_count: 10, flaky: true, same_code_flip: true }
      end

      def self.historical_failure_signatures(repository:, suite_name:, name:, exclude_workflow: nil)
        [ "expected ready" ]
      end

      def self.grader_failure_explained_by_tests?(**) = true
    end
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])

    expect { handler.call }.not_to raise_error

    manifest = workflow.reload.artifact(LandingValidationManifest::ARTIFACT_KEY)
    expect(manifest).to include("head_sha" => "abc123")
    expect(manifest["targets"]).to contain_exactly(
      include("name" => "rspec", "outcome" => GraderOutcome::TEST_FAILED,
              "accepted_failure" => Adjudicators::KnownFlakyFailure.name)
    )
    expect(LandingValidationManifest.verify(manifest, expected_sha: "abc123")).to be_ok
  end

  it "fails for infrastructure when the other required failure is dismissed as flaky" do
    job.repository.update!(known_flaky_failure_dismissal_enabled: true)
    flaky_step = workflow.steps.find_by!(kind: "grader")
    flaky_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    flaky_step.update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "exit_code" => 1 }
    )
    infrastructure_step = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 100,
      iteration: 1,
      loop_id: loop_id,
      state: "failed",
      details: { "name" => "lint", "required" => true }
    )
    infrastructure_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
      .create_run_failure_classification!(
        classification: "worker_died",
        confidence: 0.95,
        retryable: true,
        reason: "The worker or agent process disappeared while the run was active.",
        classified_at: Time.current
      )
    provider = Class.new do
      def self.failed_test_cases(run:, grader_name:)
        return [] unless grader_name == "rspec"

        [
          {
            "suite_name" => "spec/models/widget_spec.rb",
            "name" => "occasionally flakes",
            "failure_message" => "expected ready"
          }
        ]
      end

      def self.flakiness_score(repository:, suite_name:, name:)
        { score: 0.3, failed_count: 3, total_count: 10, flaky: true, same_code_flip: true }
      end

      def self.historical_failure_signatures(repository:, suite_name:, name:, exclude_workflow: nil)
        [ "expected ready" ]
      end

      def self.grader_failure_explained_by_tests?(**) = true
    end
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])

    expect { handler.call }.to raise_error(
      Steps::Base::StepFailed,
      "required graders failed due to infrastructure: lint"
    )

    expect(flaky_step.reload.details.fetch("accepted_failure")).to include(
      "adjudicator" => Adjudicators::KnownFlakyFailure.name
    )
    expect(step.reload.details).to include(
      Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true
    )
  end

  it "does not dismiss a required grader failure whose test has no confirmed-flaky history" do
    job.repository.update!(known_flaky_failure_dismissal_enabled: true)
    grader_step = workflow.steps.find_by!(kind: "grader")
    grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_step.update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "exit_code" => 1 }
    )
    provider = Class.new do
      def self.failed_test_cases(run:, grader_name:)
        [ { "suite_name" => "spec/models/widget_spec.rb", "name" => "does the new thing" } ]
      end

      def self.flakiness_score(repository:, suite_name:, name:) = nil
    end
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")

    expect(workflow.reload.artifact("known_flaky_grader_failure")).to be_nil
  end

  it "dismisses a required grader failure whose only failing tests have a same-SHA isolated repro non-reproduction" do
    job.repository.update!(isolated_repro_dismissal_enabled: true)
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "abc123")
    grader_step = workflow.steps.find_by!(kind: "grader")
    grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_step.update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "exit_code" => 1 }
    )
    provider = Class.new do
      def self.failed_test_cases(run:, grader_name:)
        [ { "suite_name" => "spec/services/steps/preflight_grader_fanout_spec.rb", "name" => "makes every preflight grader ready" } ]
      end

      def self.isolated_repro_evidence(repository:, suite_name:, name:, sha:)
        return nil unless sha == "abc123"

        { reproduced: false, recorded_at: Time.current }
      end

      def self.grader_failure_explained_by_tests?(**) = true
    end
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])

    expect { handler.call }.not_to raise_error

    artifact = workflow.reload.artifact("isolated_repro_grader_failure")
    expect(artifact).to include(
      "grader_step_ids" => [ grader_step.id ],
      "grader_names" => [ "rspec" ],
      "sha" => "abc123",
      "tests" => [
        include(
          "suite_name" => "spec/services/steps/preflight_grader_fanout_spec.rb",
          "name" => "makes every preflight grader ready",
          "reproduced" => false
        )
      ]
    )
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include("did not reproduce in agent-run isolated repro attempts")
  end

  it "does not dismiss a required grader failure whose isolated repro evidence is for a different SHA" do
    job.repository.update!(isolated_repro_dismissal_enabled: true)
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "abc123")
    grader_step = workflow.steps.find_by!(kind: "grader")
    grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_step.update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "exit_code" => 1 }
    )
    provider = Class.new do
      def self.failed_test_cases(run:, grader_name:)
        [ { "suite_name" => "spec/models/widget_spec.rb", "name" => "does the new thing" } ]
      end

      def self.isolated_repro_evidence(repository:, suite_name:, name:, sha:) = nil
    end
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")

    expect(workflow.reload.artifact("isolated_repro_grader_failure")).to be_nil
  end

  it "consumes grader-recorded base-revision evidence without launching another retry" do
    job.repository.update!(ci_health: "healthy", grader_health: "broken", last_health_checked_sha: "main123")
    MainBranchHealth::HealthCheck.record_grader_workflow(
      repository: job.repository,
      sha: "main123",
      grader_health: "broken",
      grader_failed_names: [ "rspec" ]
    )
    grader_step = workflow.steps.find_by!(kind: "grader")
    candidate_run = grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_step.update!(
      state: "failed",
      details: {
        "name" => "rspec",
        "required" => true,
        "failures" => "allow_inherited",
        "exit_code" => 1,
        "base_retry" => { "strategy" => "files_as_args" },
        "base_retry_result" => {
          "ran" => true,
          "inherited" => true,
          "reason" => "base_retry_failed_cases_match",
          "command" => "bin/rspec-fast spec/models/widget_spec.rb",
          "base_failed_identities" => [ "spec/models/widget_spec.rb\0Widget fails" ],
          "introduced_failed_identities" => []
        }
      }
    )
    provider = Class.new do
      def self.test_case_count(run:, grader_name:) = 1
      def self.failed_test_identities(run:, grader_name:) = [ "spec/models/widget_spec.rb\0Widget fails" ]
      def self.failed_test_cases(run:, grader_name:)
        [
          {
            "suite_name" => "spec/models/widget_spec.rb",
            "name" => "Widget fails",
            "file_path" => "spec/models/widget_spec.rb",
            "identity" => "spec/models/widget_spec.rb\0Widget fails"
          }
        ]
      end
    end
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])
    allow(BaseRevisionRetry).to receive(:call)

    expect { handler.call }.not_to raise_error

    expect(BaseRevisionRetry).not_to have_received(:call)
    classification = workflow.reload.artifact("inherited_main_branch_grader_failure")["classifications"].first
    expect(classification).to include(
      "reason" => "base_retry_failed_cases_match",
      "base_retry_command" => "bin/rspec-fast spec/models/widget_spec.rb"
    )
  end

  it "consumes grader-recorded base-revision evidence for a landing base with no exact health row" do
    workflow.update!(trigger_kind: "merge_train")
    workflow.set_artifact!("merge_train_base_sha", "trainbase123")
    job.repository.update!(ci_health: "healthy", grader_health: "broken", last_health_checked_sha: "oldermain123")
    grader_step = workflow.steps.find_by!(kind: "grader")
    candidate_run = grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_step.update!(
      state: "failed",
      details: {
        "name" => "rspec",
        "required" => true,
        "failures" => "allow_inherited",
        "exit_code" => 1,
        "base_retry" => { "strategy" => "files_as_args" },
        "base_retry_result" => {
          "ran" => true,
          "inherited" => true,
          "reason" => "base_retry_failed_cases_match",
          "command" => "bin/rspec-fast spec/services/query_spec.rb",
          "base_failed_identities" => [ "spec/services/query_spec.rb\0uses index" ],
          "introduced_failed_identities" => []
        }
      }
    )
    provider = Class.new do
      def self.test_case_count(run:, grader_name:) = 1
      def self.failed_test_identities(run:, grader_name:) = [ "spec/services/query_spec.rb\0uses index" ]
      def self.failed_test_cases(run:, grader_name:)
        [
          {
            "suite_name" => "spec/services/query_spec.rb",
            "name" => "uses index",
            "file_path" => "spec/services/query_spec.rb",
            "identity" => "spec/services/query_spec.rb\0uses index"
          }
        ]
      end
    end
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])
    allow(BaseRevisionRetry).to receive(:call)

    expect { handler.call }.not_to raise_error

    expect(BaseRevisionRetry).not_to have_received(:call)
    artifact = workflow.reload.artifact("inherited_main_branch_grader_failure")
    expect(artifact["evidence"]).to include(
      "source" => "base_retry",
      "sha" => "trainbase123",
      "failed_names" => [ "rspec" ]
    )
    expect(artifact["classifications"].first).to include(
      "reason" => "base_retry_failed_cases_match",
      "base_retry_command" => "bin/rspec-fast spec/services/query_spec.rb"
    )
  end

  it "uses cached main-health workflow test cases before base-revision retry" do
    job.repository.update!(ci_health: "healthy", grader_health: "broken", last_health_checked_sha: "main123")
    base_workflow = Workflow.create!(job: job, trigger_kind: "main_grader")
    base_step = Step.create!(
      workflow: base_workflow,
      kind: "grader",
      position: 1,
      state: "failed",
      details: { "name" => "rspec" }
    )
    base_run = base_step.runs.create!(job: job, trigger_kind: "main_grader", state: "failed")
    MainBranchHealth::HealthCheck.record_grader_workflow(
      repository: job.repository,
      workflow: base_workflow,
      sha: "main123",
      grader_health: "broken",
      grader_failed_names: [ "rspec" ]
    )
    grader_step = workflow.steps.find_by!(kind: "grader")
    candidate_run = grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_step.update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "failures" => "allow_inherited", "exit_code" => 1 }
    )
    provider = Class.new do
      def self.test_case_count(run:, grader_name:) = 1

      def self.failed_test_identities(run:, grader_name:)
        case run
        when @candidate_run, @base_run
          [ "spec/models/widget_spec.rb\0Widget fails" ]
        else
          []
        end
      end

      def self.bind(candidate_run:, base_run:)
        @candidate_run = candidate_run
        @base_run = base_run
        self
      end
    end.bind(candidate_run: candidate_run, base_run: base_run)
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([ provider ])
    allow(BaseRevisionRetry).to receive(:call)

    expect { handler.call }.not_to raise_error

    expect(BaseRevisionRetry).not_to have_received(:call)
    classification = workflow.reload.artifact("inherited_main_branch_grader_failure")["classifications"].first
    expect(classification).to include(
      "reason" => "failed_cases_match_base",
      "candidate_failed_case_count" => 1,
      "base_failed_case_count" => 1
    )
  end

  it "uses cached base output before full-command base-revision retry" do
    job.repository.update!(ci_health: "healthy", grader_health: "broken", last_health_checked_sha: "main123")
    base_workflow = Workflow.create!(job: job, trigger_kind: "main_grader")
    base_step = Step.create!(
      workflow: base_workflow,
      kind: "grader",
      position: 1,
      state: "failed",
      details: {
        "name" => "website-build",
        "output" => "Build failed: missing generated plugin data\n"
      }
    )
    base_run = base_step.runs.create!(job: job, trigger_kind: "main_grader", state: "failed")
    GraderConclusion.create!(
      repository: job.repository,
      job: job,
      workflow: base_workflow,
      step: base_step,
      run: base_run,
      commit_sha: "main123",
      grader_fingerprint: "base-fingerprint",
      grader_name: "website-build",
      status: "failed",
      checked_at: Time.current
    )
    MainBranchHealth::HealthCheck.record_grader_workflow(
      repository: job.repository,
      workflow: base_workflow,
      sha: "main123",
      grader_health: "broken",
      grader_failed_names: [ "website-build" ]
    )
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: {
        "name" => "website-build",
        "command" => "npm run website-build",
        "required" => true,
        "failures" => "allow_inherited",
        "exit_code" => 1,
        "output" => "Build failed: missing generated plugin data\n",
        "base_retry" => { "strategy" => "full_command" }
      }
    )
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([])
    allow(BaseRevisionRetry).to receive(:call)

    expect { handler.call }.not_to raise_error

    expect(BaseRevisionRetry).not_to have_received(:call)
    classification = workflow.reload.artifact("inherited_main_branch_grader_failure")["classifications"].first
    expect(classification).to include("reason" => "output_fingerprint_matches_base")
  end

  it "consumes grader-recorded full-command retry evidence for a non-test grader" do
    job.repository.update!(ci_health: "healthy", grader_health: "broken", last_health_checked_sha: "main123")
    MainBranchHealth::HealthCheck.record_grader_workflow(
      repository: job.repository,
      sha: "main123",
      grader_health: "broken",
      grader_failed_names: [ "website-build" ]
    )
    grader_step = workflow.steps.find_by!(kind: "grader")
    grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_step.update!(
      state: "failed",
      details: {
        "name" => "website-build",
        "command" => "npm run website-build",
        "required" => true,
        "failures" => "allow_inherited",
        "exit_code" => 1,
        "output" => "Build failed: missing generated plugin data\n",
        "base_retry" => { "strategy" => "full_command" },
        "base_retry_result" => {
          "ran" => true,
          "inherited" => true,
          "reason" => "base_retry_full_command_failed_same_output",
          "command" => "npm run website-build",
          "base_failed_identities" => [],
          "introduced_failed_identities" => []
        }
      }
    )
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([])
    allow(BaseRevisionRetry).to receive(:call)

    expect { handler.call }.not_to raise_error

    expect(BaseRevisionRetry).not_to have_received(:call)
    classification = workflow.reload.artifact("inherited_main_branch_grader_failure")["classifications"].first
    expect(classification).to include(
      "reason" => "base_retry_full_command_failed_same_output",
      "base_retry_command" => "npm run website-build"
    )
  end

  it "does not pass inherited-looking grader failures under strict failure policy" do
    job.repository.update!(ci_health: "healthy", grader_health: "broken", last_health_checked_sha: "main123")
    MainBranchHealth::HealthCheck.record_grader_workflow(
      repository: job.repository,
      sha: "main123",
      grader_health: "broken",
      grader_failed_names: [ "rspec" ]
    )
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: { "name" => "rspec", "required" => true, "failures" => "strict", "exit_code" => 1 }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")
  end

  it "dismisses a required grader failure verified by report_main_concern plus a matching base-revision retry" do
    repair_step = Step.create!(workflow: workflow, kind: "landing_fix", position: 99, iteration: step.iteration, loop_id: loop_id)
    repair_run = repair_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", iteration: step.iteration)
    MainBranchHealth::ConcernReport.create!(
      repository: job.repository,
      job: job,
      workflow: workflow,
      run: repair_run,
      reason: "work-engine-simulations intermittently fails; reproduces on base too"
    )
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: {
        "name" => "work-engine-simulations",
        "command" => "bin/simulator",
        "required" => true,
        "failures" => "allow_inherited",
        "exit_code" => 1,
        "output" => "1 scenario stuck\n",
        "base_retry" => { "strategy" => "full_command" }
      }
    )
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([])
    allow(BaseRevisionRetry).to receive(:call).and_return(
      BaseRevisionRetry::Result.new(
        ran: true, inherited: true, reason: "base_retry_full_command_failed_different_output",
        command: "bin/simulator", base_failed_identities: [], introduced_failed_identities: [], output: "boom", method: "full_command"
      )
    )

    expect { handler.call }.not_to raise_error

    grader_step = workflow.steps.find_by!(kind: "grader")
    expect(grader_step.details["accepted_failure"]).to include("adjudicator" => "reported_main_concern")
    artifact = workflow.reload.artifact("main_concern_verified_grader_failure")
    expect(artifact).to include("grader_names" => [ "work-engine-simulations" ])
  end

  it "still fails collection when report_main_concern was filed but base_retry shows the base revision passing" do
    repair_step = Step.create!(workflow: workflow, kind: "landing_fix", position: 99, iteration: step.iteration, loop_id: loop_id)
    repair_run = repair_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", iteration: step.iteration)
    MainBranchHealth::ConcernReport.create!(
      repository: job.repository,
      job: job,
      workflow: workflow,
      run: repair_run,
      reason: "claims pre-existing, but isn't"
    )
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: {
        "name" => "work-engine-simulations",
        "command" => "bin/simulator",
        "required" => true,
        "failures" => "allow_inherited",
        "exit_code" => 1,
        "output" => "1 scenario stuck\n",
        "base_retry" => { "strategy" => "full_command" }
      }
    )
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:test_evidence).and_return([])
    allow(BaseRevisionRetry).to receive(:call).and_return(
      BaseRevisionRetry::Result.new(
        ran: true, inherited: false, reason: "base_retry_full_command_base_passed",
        command: "bin/simulator", base_failed_identities: [], introduced_failed_identities: [], output: "", method: "full_command"
      )
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: work-engine-simulations")
  end

  it "records a reusable validation artifact when required graders pass" do
    handler.call

    expect(workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
      "required_graders_passed" => true,
      "head_sha" => "abc123",
      "tree_sha" => "abc123",
      "base_sha" => "abc123",
      "base_ref" => job.effective_base_branch
    )
  end

  it "uses the base SHA captured by grader fanout without reading the local workspace" do
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY, "captured-base")
    git = instance_double(GitRunner, run: "abc123\n")
    allow(GitRunner).to receive(:new).and_return(git)
    expect(git).not_to receive(:run).with("rev-parse", "origin/main", chdir: anything)

    handler.call

    expect(workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
      "base_sha" => "captured-base"
    )
  end

  it "records auto_merge base semantics on the landing validation artifact" do
    job.update!(mergeability_base_sha: "base123", mergeability_base_ref: "main")
    workflow.update!(trigger_kind: "auto_merge")

    handler.call

    expect(workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
      "head_sha" => "abc123",
      "base_sha" => "base123",
      "base_ref" => "main"
    )
  end

  it "records a SHA-bound validation manifest with typed outcomes when landing graders pass" do
    job.update!(state: "landing", mergeability_base_sha: "base123", mergeability_base_ref: "main")
    workflow.update!(trigger_kind: "auto_merge")
    workflow.set_artifact!(LandingValidationManifest::CI_TARGET_SET_ARTIFACT_KEY, "targets" => [ { "target_label" => "//:grade/ci_only", "affected" => true } ])

    handler.call

    manifest = workflow.reload.artifact(LandingValidationManifest::ARTIFACT_KEY)
    expect(manifest).to include("head_sha" => "abc123", "base_sha" => "base123", "base_ref" => "main", "trigger_kind" => "auto_merge")
    expect(manifest["targets"]).to all(include("outcome" => "passed", "source" => "ran"))
    expect(manifest["targets"]).not_to be_empty
    expect(manifest.dig("ci_phase_target_set", "targets", 0, "target_label")).to eq("//:grade/ci_only")
  end

  it "does not shadow an earlier manifest when this pass reused a cached conclusion and ran nothing" do
    job.update!(state: "landing", mergeability_base_sha: "base123", mergeability_base_ref: "main")
    workflow.update!(trigger_kind: "auto_merge")
    allow(handler).to receive(:current_iteration_graders).and_return([])

    handler.send(:instance_variable_set, :@manifest_grader_steps, [])
    handler.send(:record_validation_manifest!, head_sha: "abc123", base_sha: "base123", base_ref: "main")

    expect(workflow.reload.artifact(LandingValidationManifest::ARTIFACT_KEY)).to be_nil
  end

  it "does not record a landing manifest for main grader workflows" do
    workflow.update!(trigger_kind: "main_grader")

    handler.call

    expect(workflow.reload.artifact(LandingValidationManifest::ARTIFACT_KEY)).to be_nil
  end

  it "notifies the landing validation prefetcher after auto_merge graders pass" do
    job.update!(state: "landing", mergeability_base_sha: "base123", mergeability_base_ref: "main")
    workflow.update!(trigger_kind: "auto_merge")
    allow(LandingValidationPrefetcher).to receive(:after_landing_graders_passed)

    handler.call

    expect(LandingValidationPrefetcher).to have_received(:after_landing_graders_passed).with(workflow: workflow)
  end

  it "records speculative landing base tree semantics on the validation artifact" do
    workflow.update!(trigger_kind: "landing_validation")
    workflow.set_artifact!("predicted_base_sha", "predicted-base")
    workflow.set_artifact!("predicted_base_tree_sha", "predicted-tree")
    workflow.set_artifact!("predicted_base_ref", "main")

    handler.call

    expect(workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
      "head_sha" => "abc123",
      "base_sha" => "predicted-base",
      "base_tree_sha" => "predicted-tree",
      "base_ref" => "main",
      "validation_source" => "speculative_landing"
    )
  end

  it "records merge_train integration branch base semantics on the landing validation artifact" do
    epic = Factories.epic(user: job.user, repository: job.repository)
    train = MergeTrain.create!(epic: epic, repository: job.repository, base_branch: "master")
    workflow.update!(trigger_kind: "merge_train")
    workflow.set_artifact!("merge_train_id", train.id)
    workflow.set_artifact!("merge_train_base_sha", "trainbase123")

    handler.call

    expect(workflow.reload.artifact(LandingValidationCache::ARTIFACT_KEY)).to include(
      "head_sha" => "abc123",
      "base_sha" => "trainbase123",
      "base_ref" => "master"
    )
  end

  describe "current_head_sha artifact-first lookup" do
    it "reads HEAD SHA from the workflow artifact when ARTIFACT_HEAD_SHA_KEY is present" do
      workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "artifact-sha")
      workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "fp")

      handler.call

      expect(GraderConclusion.where(workflow: workflow, grader_name: "tests").sole.commit_sha).to eq("artifact-sha")
    end

    it "does not call git rev-parse HEAD when ARTIFACT_HEAD_SHA_KEY is present" do
      workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "artifact-sha")

      git = instance_double(GitRunner)
      allow(GitRunner).to receive(:new).and_return(git)
      expect(git).not_to receive(:run).with("rev-parse", "HEAD", chdir: anything)

      handler.call
    end

    it "falls back to git rev-parse HEAD when ARTIFACT_HEAD_SHA_KEY is absent" do
      workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "fp")
      # ARTIFACT_HEAD_SHA_KEY is not set — before block's git double returns "abc123\n"

      handler.call

      expect(GraderConclusion.where(workflow: workflow, grader_name: "tests").sole.commit_sha).to eq("abc123")
    end
  end

  describe "cache-write logging" do
    it "logs that the grader conclusion was cached when SHA and grader steps are present" do
      workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "abc123def")
      workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "grade-fingerprint")

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("grader conclusion cached for abc123d")
      expect(chunks).to include("fingerprint: grade-fi")
    end

    it "logs that the grader conclusion was not cached when SHA is unavailable" do
      git = instance_double(GitRunner)
      allow(GitRunner).to receive(:new).and_return(git)
      allow(git).to receive(:run).and_raise(StandardError, "git gone")

      handler.call

      chunks = run.reload.job_logs.pluck(:chunk).join("\n")
      expect(chunks).to include("grader conclusion NOT cached")
      expect(chunks).to include("sha=nil")
    end
  end

  it "copies timeout metadata into iteration artifacts" do
    workflow.steps.find_by!(kind: "grader").update!(
      state: "failed",
      details: {
        "name" => "react-tests",
        "required" => true,
        "exit_code" => 1,
        "duration_s" => 5.0,
        "timed_out" => false,
        "output" => "Error: Test timed out in 5000ms."
      }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /required graders failed/)

    iteration = workflow.reload.artifact("iterations").first
    expect(iteration.first).to include(
      "name" => "react-tests",
      "timed_out" => false,
      "output" => "Error: Test timed out in 5000ms."
    )
  end

  it "treats a timeout without assertion evidence as infrastructure and records operator evidence" do
    grader = workflow.steps.find_by!(kind: "grader")
    grader.update!(
      state: "failed",
      details: {
        "name" => "rspec",
        "required" => true,
        "timeout_minutes" => 60,
        "configured_timeout_s" => 3600,
        "duration_s" => 3608.4,
        "timed_out" => true,
        "process_outcome" => "timed_out",
        "output" => "720 examples, 0 failures"
      }
    )

    # The outcome reason is "timed_out"; the Problem code is "timeout". The
    # mismatch fell through to worker_died, mislabelling every grader timeout.
    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed due to infrastructure: rspec") { |error|
      expect(error.problem&.code).to eq("timeout")
    }

    expect(step.reload.details).to include(
      Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true
    )
    expect(workflow.reload.artifact("grader_infrastructure_failures")).to contain_exactly(
      include(
        "grader_name" => "rspec",
        "configured_timeout_s" => 3600,
        "observed_duration_s" => 3608.4,
        "process_outcome" => "timed_out",
        "assertion_failures_present" => false
      )
    )
  end

  it "preserves a real assertion failure when another required grader times out" do
    timed_out = workflow.steps.find_by!(kind: "grader")
    timed_out.update!(
      state: "failed",
      details: { "name" => "integration", "required" => true, "timed_out" => true, "duration_s" => 60.0 }
    )
    assertion = Step.create!(
      workflow: workflow, kind: "grader", position: 100, iteration: 1, loop_id: loop_id,
      state: "failed", details: { "name" => "rspec", "required" => true, "exit_code" => 1, "output" => "1 failure" }
    )
    assertion.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")
    expect(step.reload.details[Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY]).to be_nil
    expect(workflow.reload.artifact("grader_infrastructure_failures")).to contain_exactly(
      include(
        "grader_name" => "integration",
        "process_outcome" => "timed_out",
        "assertion_failures_present" => false
      )
    )
  end

  it "preserves assertion failures recorded before the grader worker died" do
    grader = workflow.steps.find_by!(kind: "grader")
    grader.update!(state: "failed", details: { "name" => "rspec", "required" => true })
    grader_run = grader.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_run.create_run_failure_classification!(
      classification: "worker_died", confidence: 0.95, retryable: true,
      reason: "The worker disappeared after reporting a failure.", classified_at: Time.current
    )
    allow(TestEvidenceLookup).to receive(:failed_test_cases_for)
      .with(grader_run, "rspec")
      .and_return([ { "suite_name" => "Widget", "name" => "fails" } ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")

    expect(step.reload.details[Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY]).to be_nil
    expect(workflow.reload.artifact("grader_infrastructure_failures")).to be_nil
  end

  it "preserves assertion failures recorded before a required grader was cancelled" do
    grader = workflow.steps.find_by!(kind: "grader")
    grader.update!(state: "cancelled", details: { "name" => "rspec", "required" => true, "cancelled" => true })
    grader_run = grader.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "cancelled")
    allow(TestEvidenceLookup).to receive(:failed_test_cases_for)
      .with(grader_run, "rspec")
      .and_return([ { "suite_name" => "Widget", "name" => "fails" } ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")

    expect(step.reload.details[Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY]).to be_nil
    expect(workflow.reload.artifact("grader_infrastructure_failures")).to be_nil
  end

  it "records grader loop timing and rollout metrics" do
    base_time = Time.zone.parse("2026-07-31 12:00:00 UTC")
    workflow.steps.where(kind: "grader").delete_all
    grader_steps = [
      [ "alpha", base_time, base_time + 0.30.seconds ],
      [ "beta", base_time + 0.02.seconds, base_time + 0.32.seconds ],
      [ "gamma", base_time + 0.04.seconds, base_time + 0.34.seconds ]
    ].each_with_index.map do |(name, started_at, finished_at), index|
      Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 100 + index,
        iteration: 1,
        loop_id: loop_id,
        state: "succeeded",
        started_at: started_at,
        finished_at: finished_at,
        details: {
          "name" => name,
          "required" => true,
          "duration_s" => 0.30,
          "immutable_source_checkout" => { "worker_storage_key" => "worker-#{index % 2}" },
          "prepare_cache" => { "status" => index.zero? ? "miss" : "hit" }
        }
      )
    end
    grader_steps.each_with_index do |grader_step, index|
      grader_run = grader_step.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        created_at: base_time - (index + 1).seconds,
        started_at: grader_step.started_at,
        finished_at: grader_step.finished_at
      )
    end

    handler.call

    measurement = workflow.reload.artifact("grader_loops").first
    expect(measurement).to include(
      "iteration" => 1,
      "grader_count" => 3,
      "wall_clock_s" => be_within(0.001).of(0.34),
      "summed_duration_s" => be_within(0.001).of(0.9),
      "failed_required_count" => 0,
      "queue_wait_avg_s" => be_within(0.001).of(2.02),
      "queue_wait_max_s" => be_within(0.001).of(3.04),
      "worker_spread" => 2,
      "worker_keys" => contain_exactly("storage:worker-0", "storage:worker-1"),
      "prepare_cache_hits" => 2,
      "prepare_cache_misses" => 1,
      "source_snapshot_mismatch_count" => 0,
      "infrastructure_failure_count" => 0
    )
    metrics = workflow.artifact(LandingThroughputMetrics::ARTIFACT_KEY).dig("grader_loops").first
    expect(metrics).to include(
      "iteration" => 1,
      "grader_count" => 3,
      "wall_clock_s" => be_within(0.001).of(0.34),
      "summed_duration_s" => be_within(0.001).of(0.9),
      "failed_required_count" => 0,
      "outcome" => "passed",
      "queue_wait_avg_s" => be_within(0.001).of(2.02),
      "queue_wait_max_s" => be_within(0.001).of(3.04),
      "worker_spread" => 2,
      "prepare_cache_hits" => 2,
      "prepare_cache_misses" => 1,
      "source_snapshot_mismatch_count" => 0,
      "infrastructure_failure_count" => 0
    )
    expect(metrics).not_to have_key("cap")
    expect(metrics).not_to have_key("parallelism_speedup")
    expect(metrics).not_to have_key("parallelism_efficiency")
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include(
      "grader wall-clock 0.3s vs summed duration 0.9s; worker spread 2 worker(s); queue wait avg 2.02s max 3.04s"
    )
  end

  it "records source snapshot and infrastructure failure counts for failed immutable graders" do
    base_time = Time.zone.parse("2026-07-31 12:00:00 UTC")
    workflow.steps.where(kind: "grader").delete_all
    grader_step = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 100,
      iteration: 1,
      loop_id: loop_id,
      state: "failed",
      started_at: base_time,
      finished_at: base_time + 0.5.seconds,
      details: { "name" => "rspec", "required" => true, "duration_s" => 0.5 }
    )
    grader_run = grader_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      state: "failed",
      created_at: base_time - 2.seconds,
      started_at: base_time,
      finished_at: base_time + 0.5.seconds
    )
    grader_run.create_run_failure_classification!(
      classification: "source_snapshot_metadata_invalid",
      confidence: 0.95,
      retryable: true,
      reason: "Workflow source snapshot metadata is missing.",
      classified_at: Time.current
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed due to infrastructure: rspec")

    metrics = workflow.reload.artifact("grader_loops").first
    expect(metrics).to include(
      "source_snapshot_mismatch_count" => 1,
      "infrastructure_failure_count" => 1,
      "queue_wait_avg_s" => 2.0,
      "queue_wait_max_s" => 2.0
    )
    expect(GraderConclusion.where(workflow: workflow)).to be_empty
    expect(step.reload.details["transient_only_required_grader_failure"]).to eq(true)
  end

  it "marks the step as a transient-only failure when the only failing required graders are worker_died on the exact landed commit" do
    workflow.steps.where(kind: "grader").delete_all
    grader_step = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 100,
      iteration: 1,
      loop_id: loop_id,
      state: "failed",
      details: { "name" => "rspec", "required" => true }
    )
    grader_run = grader_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
    grader_run.create_run_failure_classification!(
      classification: "worker_died",
      confidence: 0.95,
      retryable: true,
      reason: "The worker or agent process disappeared while the run was active.",
      classified_at: Time.current
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed due to infrastructure: rspec")

    expect(step.reload.details["transient_only_required_grader_failure"]).to eq(true)
  end

  it "does not mark the step transient-only when a real (non-infrastructure) required grader also failed" do
    workflow.steps.where(kind: "grader").delete_all
    worker_died_step = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 100,
      iteration: 1,
      loop_id: loop_id,
      state: "failed",
      details: { "name" => "rspec", "required" => true }
    )
    worker_died_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
      .create_run_failure_classification!(
        classification: "worker_died",
        confidence: 0.95,
        retryable: true,
        reason: "The worker or agent process disappeared while the run was active.",
        classified_at: Time.current
      )
    real_failure_step = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 101,
      iteration: 1,
      loop_id: loop_id,
      state: "failed",
      details: { "name" => "lint", "required" => true }
    )
    real_failure_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")
      .create_run_failure_classification!(
        classification: "grader_failure",
        confidence: 0.9,
        retryable: false,
        reason: "A configured grader command failed.",
        classified_at: Time.current
      )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: lint")

    expect(step.reload.details["transient_only_required_grader_failure"]).to be_nil
  end

  it "ignores stale infrastructure classifications on grader steps that ultimately succeeded" do
    base_time = Time.zone.parse("2026-07-31 12:00:00 UTC")
    grader_step = workflow.steps.find_by!(kind: "grader")
    grader_step.update!(
      state: "succeeded",
      started_at: base_time,
      finished_at: base_time + 0.5.seconds,
      details: grader_step.details.to_h.merge("duration_s" => 0.5)
    )
    stale_failed_run = grader_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      state: "failed",
      created_at: base_time - 2.seconds,
      started_at: base_time,
      finished_at: base_time + 0.5.seconds
    )
    stale_failed_run.create_run_failure_classification!(
      classification: "worker_died",
      confidence: 0.95,
      retryable: true,
      reason: "The worker disappeared before the terminal race was reconciled.",
      classified_at: Time.current
    )

    expect { handler.call }.not_to raise_error

    metrics = workflow.reload.artifact("grader_loops").first
    expect(metrics).to include(
      "failed_required_count" => 0,
      "infrastructure_failure_count" => 0
    )
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include(
      "[grader_collect] all required graders passed"
    )
  end

  it "batch-loads rollout metric inputs for grader batches" do
    base_time = Time.zone.parse("2026-07-31 12:00:00 UTC")
    workflow.steps.where(kind: "grader").delete_all
    grader_steps = 6.times.map do |index|
      Step.create!(
        workflow: workflow,
        kind: "grader",
        position: 100 + index,
        iteration: 1,
        loop_id: loop_id,
        state: "succeeded",
        started_at: base_time + index.seconds,
        finished_at: base_time + index.seconds + 0.5.seconds,
        details: { "name" => "grader-#{index}", "required" => true, "duration_s" => 0.5 }
      )
    end
    grader_steps.each do |grader_step|
      grader_run = grader_step.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "succeeded",
        created_at: base_time - 1.second,
        started_at: grader_step.started_at,
        finished_at: grader_step.finished_at
      )
      grader_run.create_run_failure_classification!(
        classification: "grader_failure",
        confidence: 0.9,
        retryable: false,
        reason: "not used for passed rollout metrics",
        classified_at: Time.current
      )
    end

    queries = capture_sql { handler.call }

    expect(selects_from(queries, "runs").grep(/"runs"\."step_id" IN/).size).to eq(1)
    expect(selects_from(queries, "run_failure_classifications").size).to eq(1)
  end

  it "records failed grader loop metrics before raising" do
    base_time = Time.zone.parse("2026-07-31 12:00:00 UTC")
    workflow.update!(trigger_kind: "auto_merge")
    workflow.steps.where(kind: "grader").delete_all
    Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 100,
      iteration: 1,
      loop_id: loop_id,
      state: "failed",
      started_at: base_time,
      finished_at: base_time + 0.5.seconds,
      details: { "name" => "rspec", "required" => true, "duration_s" => 0.5 }
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec")

    metrics = workflow.reload.artifact(LandingThroughputMetrics::ARTIFACT_KEY).dig("grader_loops").first
    expect(metrics).to include(
      "iteration" => 1,
      "grader_count" => 1,
      "failed_required_count" => 1,
      "outcome" => "failed"
    )
    expect(metrics).not_to have_key("cap")
  end

  describe "grade.rerun_only_failed carry-forward" do
    def carried_forward_entry(name: "lint", required: true)
      {
        "name" => name,
        "required" => required,
        "target_label" => "//:grade/#{name}",
        "source_iteration" => 0,
        "reason" => "latest target health record passed",
        "target_fingerprints" => {
          "input_fingerprint" => "input",
          "command_fingerprint" => "command",
          "environment_fingerprint" => "env"
        },
        "target_health_record_refs" => [
          {
            "target_health_record_id" => 123,
            "target_label" => "//:grade/#{name}",
            "commit_sha" => "previous123",
            "status" => "passed"
          }
        ],
        "exit_code" => 0,
        "duration_s" => 1.2,
        "log_path" => ".syrus/grade-output/iteration-1/#{name}.log",
        "log_bytes" => 42,
        "output" => "ok"
      }
    end

    it "still counts a carried-forward required grader as passing even though it has no Step this iteration" do
      workflow.set_artifact!(Steps::GraderFanout::CARRIED_FORWARD_ARTIFACT_KEY, [ carried_forward_entry ])

      expect { handler.call }.not_to raise_error

      iteration = workflow.reload.artifact("iterations").first
      expect(iteration).to include(
        include("name" => "tests", "status" => "passed"),
        include(
          "name" => "lint",
          "status" => "passed",
          "carried_forward" => true,
          "target_label" => "//:grade/lint",
          "target_health_record_refs" => [ include("target_health_record_id" => 123) ],
          "reason" => "latest target health record passed"
        )
      )
    end

    it "records a per-iteration GraderConclusion for the carried-forward grader so history has no gap" do
      workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "grade-fingerprint")
      workflow.set_artifact!(Steps::GraderFanout::CARRIED_FORWARD_ARTIFACT_KEY, [ carried_forward_entry ])

      expect { handler.call }.to change(GraderConclusion, :count).by(3)

      carried = GraderConclusion.where(workflow: workflow, grader_name: "lint").sole
      expect(carried).to have_attributes(
        repository: job.repository,
        job: job,
        commit_sha: "abc123",
        grader_fingerprint: "grade-fingerprint",
        required: true,
        status: "passed"
      )
      expect(carried.metadata).to include(
        "carried_forward" => true,
        "source_iteration" => 0,
        "target_label" => "//:grade/lint",
        "target_health_record_refs" => [ include("target_health_record_id" => 123) ],
        "target_fingerprints" => include("input_fingerprint" => "input"),
        "carry_forward_reason" => "latest target health record passed"
      )
    end

    it "still succeeds when every active grader is carried forward and none has a Step this iteration" do
      workflow.steps.where(kind: "grader").delete_all
      workflow.set_artifact!(Steps::GraderFanout::CARRIED_FORWARD_ARTIFACT_KEY, [ carried_forward_entry ])

      expect { handler.call }.not_to raise_error

      iteration = workflow.reload.artifact("iterations").first
      expect(iteration.size).to eq(1)
      expect(iteration).to include(
        include("name" => "lint", "status" => "passed", "carried_forward" => true)
      )
    end

    it "adds a synthetic pass for a deduplicated variant after its canonical grader passes" do
      workflow.set_artifact!(Steps::GraderFanout::DEDUPLICATED_ARTIFACT_KEY, [
        {
          "name" => "tests-ci",
          "required" => true,
          "target_label" => "//:grade/tests-ci",
          "canonical_name" => "tests",
          "canonical_target_label" => "//:grade/tests"
        }
      ])

      expect { handler.call }.not_to raise_error

      expect(workflow.reload.artifact("iterations").first).to include(
        include("name" => "tests", "status" => "passed"),
        include(
          "name" => "tests-ci",
          "status" => "passed",
          "carried_forward" => true,
          "reason" => "deduplicated equivalent grader variant"
        )
      )
    end
  end

  describe "empty fanout integrity" do
    before do
      workflow.steps.where(kind: "grader").delete_all
      Step.create!(
        workflow: workflow,
        kind: "grader_fanout",
        position: 100,
        iteration: step.iteration,
        loop_id: loop_id,
        state: "succeeded"
      )
    end

    it "fails retryably when fanout produced neither graders nor skip evidence" do
      expect { handler.call }
        .to raise_error(Steps::Base::StepFailed, "grader fanout completed without graders or explicit skip evidence") { |error|
          expect(error.problem.code).to eq("grader_fanout_empty")
          expect(error.problem.provenance).to eq("structured")
          expect(error.problem.retryable?).to be(true)
          expect(error.problem.evidence).to include(:fanout_step_id, :fanout_outcome)
        }
    end

    it "allows an explicitly empty configured grader plan" do
      workflow.steps.where(kind: "grader_fanout").sole.update!(
        details: { "grader_fanout_outcome" => "no_graders_configured" }
      )

      expect { handler.call }.not_to raise_error
    end

    it "allows a fanout whose target selection explicitly skipped every grader" do
      workflow.steps.where(kind: "grader_fanout").sole.update!(
        details: { "grader_fanout_outcome" => "all_graders_skipped" }
      )

      expect { handler.call }.not_to raise_error
    end

    # Regression: with no graders to run, no manifest was recorded, and the
    # landing gate refused every auto-merge and merge train in a repository
    # without graders, retrying for ever with approval kept.
    it "records SHA-bound no-graders evidence that the landing gate accepts" do
      workflow.steps.where(kind: "grader_fanout").sole.update!(
        details: { "grader_fanout_outcome" => "no_graders_configured" }
      )

      handler.call

      manifest = workflow.reload.artifact(LandingValidationManifest::ARTIFACT_KEY)
      expect(manifest).to include("head_sha" => "abc123", "no_graders_configured" => true, "targets" => [])
      expect(LandingValidationManifest.verify(manifest, expected_sha: "abc123")).to be_ok
    end

    it "records no evidence when graders exist but every one was skipped" do
      workflow.steps.where(kind: "grader_fanout").sole.update!(
        details: { "grader_fanout_outcome" => "all_graders_skipped" }
      )

      handler.call

      expect(workflow.reload.artifact(LandingValidationManifest::ARTIFACT_KEY)).to be_nil
    end
  end

  # The repair agent that runs after a failed iteration used to get whatever
  # excerpt the grader chose to keep. It now gets a preview plus a path to the
  # whole log, which means this Step has to write the log and index it.
  describe "grade log archive" do
    let(:grader_step) { workflow.steps.find_by!(kind: "grader") }

    before do
      grader_step.update!(
        state: "failed",
        details: grader_step.details.merge("name" => "rspec", "required" => true, "exit_code" => 1)
      )
      grader_run = grader_step.runs.create!(
        job: job, trigger_kind: workflow.trigger_kind, state: "failed", iteration: 1
      )
      [ "Failures:\n", "  1) Thing is broken\n", "rspec ./spec/thing_spec.rb:9 # Thing is broken\n" ]
        .each_with_index do |chunk, index|
          JobLog.create!(run: grader_run, kind: "grade_log", chunk: chunk, sequence: index)
        end
    end

    it "writes the failing grader's full log and indexes it on the workflow" do
      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /required graders failed/)

      manifest = workflow.reload.artifact(GraderLogArchive::MANIFEST_ARTIFACT_KEY)
      entry = manifest.fetch("1").sole
      expect(entry).to include("name" => "rspec", "status" => "failed")
      expect(@ws_path.join(entry["relative_path"]).read).to include("rspec ./spec/thing_spec.rb:9")
      expect(entry["preview"]).to include("Thing is broken")
    end

    it "does not archive graders that passed" do
      Step.create!(
        workflow: workflow, kind: "grader", position: 99, iteration: 1, loop_id: loop_id,
        state: "succeeded", details: { "name" => "eager-load", "required" => true, "exit_code" => 0 }
      )

      expect { handler.call }.to raise_error(Steps::Base::StepFailed)

      names = workflow.reload.artifact(GraderLogArchive::MANIFEST_ARTIFACT_KEY).fetch("1").map { |e| e["name"] }
      expect(names).to eq([ "rspec" ])
    end

    # Diagnostic plumbing for the next iteration must never be what decides
    # this one: the pass/fail verdict is computed either way.
    it "still reaches its verdict when archiving blows up" do
      allow(GraderLogArchive).to receive(:write_all!).and_raise(Errno::ENOSPC)

      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /required graders failed/)
    end
  end

  # Regression: a production grade loop regraded the same tree unchanged after
  # every focused RSpec timeout -- each round "infrastructure", each one
  # timing out identically -- until the iteration budget ran out and the Job
  # failed for an operator. A timeout is transient only until it repeats.
  describe "a required grader that times out again on the same tree" do
    let(:step) do
      Step.create!(workflow: workflow, kind: "grader_collect", position: 201, iteration: 2, loop_id: loop_id)
    end

    def timed_out_details(name: "rspec-focused", tree: "tree-1", selection: "focused-fp")
      {
        "name" => name, "required" => true, "command" => "bin/rspec-focused",
        "timeout_minutes" => 10, "duration_s" => 601.0, "exit_code" => 124,
        "timed_out" => true, "process_outcome" => "timed_out", "outcome_reason" => "timed_out",
        "source_snapshot" => { "source_sha" => "head-#{tree}", "tree_sha" => tree },
        "target_fingerprints" => { "command_fingerprint" => selection, "input_fingerprint" => "input-#{selection}" }
      }
    end

    def timed_out_grader!(iteration:, position:, **details)
      grader = Step.create!(workflow: workflow, kind: "grader", position: position, iteration: iteration,
                            loop_id: loop_id, state: "failed", details: timed_out_details(**details))
      grader_run = grader.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed", iteration: iteration)
      grader_run.create_run_failure_classification!(
        classification: "timeout", confidence: 1.0, retryable: true,
        reason: "The step reported this failure as Timeout.", classified_at: Time.current
      )
      grader
    end

    before do
      workflow.steps.find_by!(kind: "grader").destroy!
      timed_out_grader!(iteration: 1, position: 100)
    end

    it "fails the collect as a measured repeated timeout instead of a transient one" do
      current = timed_out_grader!(iteration: 2, position: 200)

      expect { handler.call }.to raise_error(
        Steps::Base::StepFailed, "required graders timed out repeatedly on the same tree: rspec-focused"
      ) { |error| expect(error.problem&.code).to eq("grader_timeout_repeated") }

      expect(step.reload.details[Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY]).to be_nil
      expect(current.reload.details.fetch(GraderTimeoutEscalation::DETAIL_KEY)).to include(
        "reason" => "unchanged_regrade_timed_out_again", "timed_out_attempts" => 2,
        "tree" => "tree-1", "selection" => "focused-fp"
      )
      expect(workflow.reload.artifact(GraderTimeoutEscalation::ARTIFACT_KEY)).to contain_exactly(
        include("grader_name" => "rspec-focused", "step_id" => current.id)
      )
      expect(Array(workflow.artifact("iterations")).last).to contain_exactly(
        include("name" => "rspec-focused", "status" => "failed", "repeated_timeout" => true)
      )
      expect(GraderConclusion.where(workflow: workflow)).to be_empty
    end

    it "still regrades once when the repair changed the tree" do
      timed_out_grader!(iteration: 2, position: 200, tree: "tree-2")

      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /due to infrastructure/) { |error|
        expect(error.problem&.code).to eq("timeout")
      }
      expect(step.reload.details[Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY]).to be(true)
    end

    it "still regrades once when the selection changed" do
      timed_out_grader!(iteration: 2, position: 200, selection: "narrower-fp")

      expect { handler.call }.to raise_error(Steps::Base::StepFailed, /due to infrastructure/)
      expect(step.reload.details[Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY]).to be(true)
    end

    it "names a repeated timeout beside a real failure as part of the measured failure" do
      timed_out_grader!(iteration: 2, position: 200)
      assertion = Step.create!(
        workflow: workflow, kind: "grader", position: 199, iteration: 2, loop_id: loop_id,
        state: "failed", details: { "name" => "rspec", "required" => true, "exit_code" => 1, "output" => "1 failure" }
      )
      assertion.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed")

      expect { handler.call }.to raise_error(Steps::Base::StepFailed, "required graders failed: rspec, rspec-focused") { |error|
        expect(error.problem&.code).to eq("grader_failure")
      }
    end
  end

  def capture_sql
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      next if payload[:name] == "SCHEMA"

      queries << sql
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  def selects_from(queries, table_name)
    queries.grep(/\ASELECT\b.*FROM "#{table_name}"/i)
  end
end
