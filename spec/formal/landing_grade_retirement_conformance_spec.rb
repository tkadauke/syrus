require "rails_helper"

RSpec.describe "LandingGradeRetirement model conformance", :real_landing_validation_gate do
  cases = FormalConformance.cases("landing_grade_retirement")

  let_it_be(:job) { Factories.job_record }

  def add_step(workflow, kind, position, loop_id:, skippable: true)
    state = skippable ? "queued" : "succeeded"
    Step.create!(workflow: workflow, kind: kind, position: position, loop_id: loop_id, iteration: 2, state: state)
  end

  def build_chain(shape)
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train")
    loop_id = SecureRandom.uuid
    repair = add_step(workflow, "landing_fix", 0, loop_id: loop_id, skippable: false)
    kinds = case shape
    when "ordinary_land" then %w[grader_collect grader grader_collect merge_train_land]
    when "land_after_rebase" then %w[grader grader_collect merge_train_land_after_rebase]
    when "foreign_before_land" then %w[grader pr_open merge_train_land]
    when "no_land" then %w[grader grader_collect]
    end
    chain = [repair]
    kinds.each_with_index do |kind, index|
      in_loop = %w[grader grader_collect].include?(kind)
      chain << add_step(workflow, kind, index + 1, loop_id: in_loop ? loop_id : nil, skippable: in_loop)
    end
    chain.each_cons(2) { |current, following| current.update!(next_step: following) }
    run = repair.runs.create!(job: job, trigger_kind: "merge_train", iteration: 2)
    [Steps::LandingFix.new(run), workflow, repair]
  end

  def exercise_land(workflow, land_step, base_moved:, evidence_binding:, run_active:)
    old_base = "old-base"
    new_base = base_moved ? "new-base" : old_base
    integration_sha = "rebased-integration"
    evidence_sha = {
      "none" => nil,
      "stale" => "stale-integration",
      "integration" => integration_sha
    }.fetch(evidence_binding)
    workflow.set_artifact!(Steps::MergeTrainLand::BASE_SHA_ARTIFACT, old_base)
    if evidence_sha
      workflow.set_artifact!(
        LandingValidationManifest::ARTIFACT_KEY,
        {
          "version" => 1,
          "head_sha" => evidence_sha,
          "tree_sha" => "integration-tree",
          "targets" => [],
          "no_graders_configured" => true
        }
      )
    end

    land_step.update!(state: run_active ? "running" : "cancelled")
    run = land_step.runs.create!(job: job, trigger_kind: "merge_train", state: run_active ? "running" : "cancelled")
    handler = Steps::MergeTrainLand.new(run)
    train = instance_double(
      MergeTrain,
      id: 17,
      base_branch: "main",
      integration_branch: "syrus/formal-fixture",
      label: "fixture train",
      members: []
    )
    client = instance_double(GithubClient)
    git = instance_double(GitRunner)
    workspace = instance_double(WorkflowWorkspace, path: Pathname.new("/tmp/formal-landing"))
    pr = OpenStruct.new(number: 42)

    allow(handler).to receive(:fetch_current_base_sha).with(train, client).and_return(new_base)
    allow(handler).to receive(:integration_branch_already_on_base?).and_return(nil)
    allow(handler).to receive(:push_integration_branch).with(train, client).and_return(integration_sha)
    allow(handler).to receive(:streaming_git).and_return(git)
    allow(handler).to receive(:workspace).and_return(workspace)
    allow(git).to receive(:run).with("rev-parse", "#{integration_sha}^{tree}", chdir: workspace.path.to_s)
      .and_return("integration-tree\n")
    allow(train).to receive(:update!)
    allow(handler).to receive(:find_or_create_integration_pr)
      .with(train, client, integration_sha: integration_sha)
      .and_return(pr)
    allow(handler).to receive(:repository).and_return(job.repository)
    allow(client).to receive(:merge_pull_request).and_return(OpenStruct.new(merged: true, sha: integration_sha))
    allow(handler).to receive(:record_integration_merge_commit!)
    allow(handler).to receive(:delete_branch_after_landing)
    allow(handler).to receive(:reconcile_members_after_landing!).and_return([])
    allow(handler).to receive(:finish_landed_train!)
    allow(handler).to receive(:log)

    handler.send(:land, train, client)
    :merged
  rescue Steps::MergeTrainLand::BaseMoved
    :base_moved_recovery
  rescue Steps::Base::RunEndedExternally => error
    raise error if run_active

    :inactive
  rescue Steps::Base::StepFailed => error
    raise unless error.problem&.code == "landing_validation_unproven"
    raise error if evidence_binding == "integration"

    :evidence_blocked
  end

  it "covers every chain and fence combination" do
    expect_input_coverage(cases, flags: %w[base_moved run_active], evidence_binding: %w[none stale integration],
      chain_shape: %w[ordinary_land land_after_rebase foreign_before_land no_land])
  end

  cases.each do |example|
    it "matches #{example.slice('chain_shape', 'base_moved', 'evidence_binding', 'run_active')}" do
      handler, workflow, repair = build_chain(example.fetch("chain_shape"))
      land = handler.send(:merge_train_land_step_after_loop)
      handler.send(:retire_grade_loop_before!, land) if example.fetch("base_moved") && land

      barriers = workflow.steps.where(loop_id: repair.loop_id, kind: "grader_collect")
      tail = land ? workflow.steps.where(position: (repair.position + 1)...land.position) : Step.none
      evidence_matches = example.fetch("evidence_binding") == "integration"
      # Negative scan fixtures have no reachable land Step. Use an unlinked
      # probe Step so their independent landing projection still exercises the
      # same production method rather than duplicating its decisions here.
      landing_probe = land || add_step(workflow, "merge_train_land", 100, loop_id: nil, skippable: false)
      outcome = exercise_land(
        workflow,
        landing_probe,
        base_moved: example.fetch("base_moved"),
        evidence_binding: example.fetch("evidence_binding"),
        run_active: example.fetch("run_active")
      )

      expect(!land.nil?).to eq(example.fetch("land_found"))
      expect(barriers.all?(&:retry_until_barrier_superseded?)).to eq(example.fetch("no_unsuperseded_barrier"))
      expect(land.present? && tail.where.not(state: "skipped").none?).to eq(example.fetch("stale_tail_clear"))
      expect(outcome == :base_moved_recovery).to eq(example.fetch("base_moved_recovery"))
      expect(evidence_matches).to eq(example.fetch("evidence_matches_integration"))
      expect(outcome == :merged).to eq(example.fetch("merged"))
    end
  end
end
