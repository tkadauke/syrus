require "rails_helper"

RSpec.describe MergeTrainMultisect, :ci_only do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:epic) { Factories.epic(user: user, repository: repository) }
  let(:owner_job) { members.last.job }
  let(:workflow) do
    Workflow.create!(
      job: owner_job,
      trigger_kind: "merge_train",
      artifacts: {
        "merge_train_id" => train.id,
        GraderLoopProgress::ARTIFACT_KEY => [
          { "iteration" => 1, "failing_set" => [ "spec/widgets_spec.rb\u0000Widget fails" ] }
        ]
      }
    )
  end
  let(:train) do
    MergeTrain.create!(epic: epic, repository: repository, base_branch: "master").tap do |record|
      member_count.times do |index|
        job = Factories.job_record(
          user: user,
          repository: repository,
          epic: epic,
          issue_number: index + 1,
          state: "landing",
          pr_number: 500 + index,
          branch_name: "syrus/issue-#{index + 1}"
        )
        MergeTrainMember.create!(merge_train: record, job: job, position: index)
      end
    end
  end
  let(:members) { train.members.includes(:job).order(:position).to_a }
  let(:member_count) { 14 }

  def evaluator_for(&block)
    lambda do |members:, role:, **|
      MergeTrainMultisect::Evaluation.new(block.call(members, role), "stubbed", {})
    end
  end

  def call_multisect(evaluator:, section_width: 4, determinism_gate: double(reproducible?: true, payload: {}))
    described_class.call(
      workflow: workflow,
      train: train,
      section_width: section_width,
      evaluator: evaluator,
      determinism_gate: determinism_gate,
      log: ->(_message) { }
    )
  end

  it "isolates a single culprit using n-way rounds rather than one grade per member" do
    culprit = members[5]
    evaluated_sections = []
    evaluator = evaluator_for do |section, role|
      evaluated_sections << section unless role == "oracle"
      section.include?(culprit)
    end

    result = call_multisect(evaluator: evaluator)

    expect(result).to be_attributed
    expect(result.member).to eq(culprit)
    candidates = result.rounds.map { |round| round.fetch("candidate_member_ids") }
    expect(candidates.size).to be > 1
    expect(candidates.first).to match_array(members.map(&:job_id))
    expect(candidates).to all(include(culprit.job_id))
    candidates.each_cons(2) { |before, after| expect(after.to_set).to be_proper_subset(before.to_set) }
    expect(evaluated_sections.size).to be < member_count
    expect(workflow.reload.artifact(described_class::ARTIFACT_KEY)["attributed_member"]["job_id"]).to eq(culprit.job_id)
  end

  it "aborts when the focused oracle does not reproduce against the full assembly" do
    evaluator = evaluator_for { |_section, _role| false }

    result = call_multisect(evaluator: evaluator)

    expect(result).not_to be_attributed
    expect(result.reason).to eq("oracle_did_not_reproduce")
    expect(workflow.reload.artifact(described_class::ARTIFACT_KEY)["reason"]).to eq("oracle_did_not_reproduce")
  end

  it "does not attribute when the reproducibility gate flags a flaky oracle" do
    gate = double(reproducible?: false, payload: { "gate" => "known_flaky_failure" })
    evaluator = evaluator_for { |_section, _role| true }

    result = call_multisect(evaluator: evaluator, determinism_gate: gate)

    expect(result).not_to be_attributed
    expect(result.reason).to eq("flaky_oracle")
  end

  it "escalates an interaction failure when two disjoint sections reproduce" do
    first_culprit = members[1]
    second_culprit = members[7]
    evaluator = evaluator_for do |section, role|
      role == "oracle" || section.include?(first_culprit) || section.include?(second_culprit)
    end

    result = call_multisect(evaluator: evaluator)

    expect(result).not_to be_attributed
    expect(result.reason).to eq("multiple_sections_reproduced")
  end

  it "checks the omitted section before attributing a graded reproducing section" do
    graded_culprit = members[1]
    omitted_culprit = members.last
    evaluator = evaluator_for do |section, role|
      role == "oracle" || section.include?(graded_culprit) || section.include?(omitted_culprit)
    end

    result = call_multisect(evaluator: evaluator)

    expect(result).not_to be_attributed
    expect(result.reason).to eq("multiple_sections_reproduced")
  end

  it "aborts instead of attributing the omitted section when every graded section is clean" do
    evaluated_roles = []
    evaluator = evaluator_for do |_section, role|
      evaluated_roles << role
      role == "oracle"
    end

    result = call_multisect(evaluator: evaluator)

    expect(result).not_to be_attributed
    expect(result.reason).to eq("no_subset_reproduced")
    expect(evaluated_roles).to eq([ "oracle", "section", "section", "section" ])
    expect(workflow.reload.artifact(described_class::ARTIFACT_KEY)["reason"]).to eq("no_subset_reproduced")
  end

  it "treats an empty focused selector as a failure to reproduce, not a pass" do
    workflow.update!(artifacts: { "merge_train_id" => train.id, GraderLoopProgress::ARTIFACT_KEY => [] })
    evaluator = evaluator_for { |_section, _role| true }

    result = call_multisect(evaluator: evaluator)

    expect(result).not_to be_attributed
    expect(result.reason).to eq("empty_focused_selector")
  end

  describe MergeTrainMultisect::FocusedEvaluator do
    let(:workspace_path) { Pathname(Dir.mktmpdir("focused-evaluator")) }
    let(:evaluator) do
      described_class.new(
        workflow: workflow,
        train: train,
        workspace_path: workspace_path
      )
    end
    let(:context) do
      described_class::GraderContext.new(
        Step.new(details: {}),
        "focused grader",
        []
      )
    end
    let(:runner_result) do
      ProcessRunner::Result.new(
        exit_status: nil,
        timed_out: true,
        stopped: false,
        silent_timed_out: false,
        operator_killed: false,
        aliveness_failed: false,
        duration_s: 0.1,
        spawned_process_id: nil
      )
    end

    after { FileUtils.remove_entry(workspace_path) if workspace_path.exist? }

    it "runs focused commands through the scrubbed grader process boundary" do
      previous_secret = ENV["UNRELATED_WORKER_SECRET"]
      ENV["UNRELATED_WORKER_SECRET"] = "must-not-leak"
      grader = nil
      allow(ProcessRunner.backend).to receive(:run).and_wrap_original do |run, request|
        next run.call(request) unless request.kind == "grader"

        grader = request
        runner_result
      end

      evaluation = evaluator.send(:run_focused_command, context, "sleep 30", [])

      expect(grader).to have_attributes(
        command: [ "bash", "-c", "sleep 30" ], network: "grader",
        timeout: described_class::TIMEOUT_SECONDS, kind: "grader", workflow: workflow
      )
      expect(grader.env).to include("RAILS_ENV" => "test", "GIT_TERMINAL_PROMPT" => "0")
      expect(grader.env).not_to have_key("UNRELATED_WORKER_SECRET")
      expect(evaluation.reason).to eq("focused_timeout")
    ensure
      ENV["UNRELATED_WORKER_SECRET"] = previous_secret
    end

    it "kills a sleeping focused command at its timeout" do
      stub_const("MergeTrainMultisect::FocusedEvaluator::TIMEOUT_SECONDS", 0.05)
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      evaluation = evaluator.send(:run_focused_command, context, "sleep 30", [])

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
      expect(evaluation.reason).to eq("focused_timeout")
      # Leave headroom for scheduler contention in parallel CI while still
      # proving the 30-second child did not run to completion.
      expect(elapsed).to be < 15
      expect(SpawnedProcess.order(:id).last).to have_attributes(
        kind: "grader",
        outcome: "timed_out",
        workflow: workflow
      )
    end
  end
end
