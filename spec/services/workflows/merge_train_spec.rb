require "rails_helper"

RSpec.describe Workflows::MergeTrain do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", auto_merge_enabled: true) }
  let_it_be(:epic) { Factories.epic(user: user, repository: repository) }
  let(:tip) { member_job(issue_number: 2) }

  def member_job(issue_number:)
    Factories.job_record(
      user: user, repository: repository, epic: epic,
      issue_number: issue_number, state: "landing",
      pr_number: 500 + issue_number, branch_name: "syrus/issue-#{issue_number}"
    )
  end

  context "without coverage configured" do
    before do
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).and_return(
        RepoDefaultBranchSyrusYml::Result.new(config: nil, source: "none", note: nil)
      )
    end

    it "materializes the assemble → build → prepare → reconcile → graders → land chain" do
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      workflow = described_class.instantiate(job: tip, artifacts: { "merge_train_id" => train.id })

      ordered_kinds = workflow.steps.order(:position).pluck(:kind)
      expect(ordered_kinds).to eq(
        %w[ merge_train_assemble merge_train_build prepare merge_train_reconcile grader_fanout grader_collect merge_train_land ]
      )
      # The reconcile agent runs the integrated suite, so dependencies are
      # installed before it rather than by it.
      expect(ordered_kinds.index("prepare")).to be < ordered_kinds.index("merge_train_reconcile")
      expect(ordered_kinds.index("merge_train_reconcile")).to be < ordered_kinds.index("grader_fanout")
      expect(Step::Kind.fetch("merge_train_reconcile").agentic).to be(true)
      expect(Step::Kind.fetch("merge_train_agent").agentic).to be(true)
      expect(workflow.trigger_kind).to eq("merge_train")
      expect(described_class.queue_name).to eq(:merges)
    end

    it "declares a bounded agent rung after the normal landing grader loop fails" do
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      workflow = described_class.instantiate(job: tip, artifacts: { "merge_train_id" => train.id })

      retry_node = workflow.chain_template.find do |node|
        node["type"] == "retry_until" &&
          Array(node["repair"]) == [ "landing_fix" ] &&
          node.dig("on_failure", StepDispatcher::LOOP_EXHAUSTED_AFTER_GRADER_FAILURE).present?
      end
      branch = retry_node.dig("on_failure", StepDispatcher::LOOP_EXHAUSTED_AFTER_GRADER_FAILURE)

      expect(branch.map { |node| node["type"] == "step" ? node["kind"] : node["type"] }).to eq(
        %w[ merge_train_agent prepare retry_until try ]
      )
      expect(branch.last).to include("type" => "try", "step" => "merge_train_land")
    end
  end

  context "with coverage configured" do
    before do
      config = SyrusYml.new("coverage:\n  sources:\n    - artifact: coverage/lcov.info\n      format: lcov\n").parse
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).and_return(
        RepoDefaultBranchSyrusYml::Result.new(config: config, source: ".syrus.yml", note: nil)
      )
    end

    it "does not insert coverage_analyze because merge trains use fast graders" do
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      workflow = described_class.instantiate(job: tip, artifacts: { "merge_train_id" => train.id })

      expect(workflow.steps.order(:position).pluck(:kind)).to eq(
        %w[ merge_train_assemble merge_train_build prepare merge_train_reconcile grader_fanout grader_collect merge_train_land ]
      )
    end
  end

  # Combining the members can leave generated files that were current on each
  # branch stale together, so the repository's generators run before every
  # grading pass -- the first one, the agent rung's, and each base-move regrade.
  context "with generated files configured" do
    before do
      config = SyrusYml.new("generated:\n  - command: bin/regen\n    sources: [\"app/**\"]\n    generates: [\"docs/x.md\"]\n").parse
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).and_return(
        RepoDefaultBranchSyrusYml::Result.new(config: config, source: ".syrus.yml", note: nil)
      )
    end

    it "regenerates before every grading pass" do
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      workflow = described_class.instantiate(job: tip, artifacts: { "merge_train_id" => train.id })

      expect(workflow.steps.order(:position).pluck(:kind)).to eq(
        %w[ merge_train_assemble merge_train_build prepare merge_train_reconcile generate grader_fanout grader_collect merge_train_land ]
      )

      loops = []
      walk = lambda do |nodes|
        Array(nodes).each do |node|
          next unless node.is_a?(Hash)

          loops << node if node["type"] == "retry_until"
          (node["on_failure"] || {}).each_value { |branch| walk.call(branch) }
        end
      end
      walk.call(workflow.chain_template)

      expect(loops.size).to be > 2
      expect(loops.map { |node| Array(node["check"]).first }).to all(eq("generate"))
    end
  end

  it "sets try_id on the merge_train_land step so StepDispatcher can find the recovery branch" do
    train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
    workflow = described_class.instantiate(job: tip, artifacts: { "merge_train_id" => train.id })

    land_step = workflow.steps.find_by!(kind: "merge_train_land")
    expect(land_step.details["try_id"]).to be_present

    try_node = workflow.chain_template.find { |n| n["type"] == "try" && n["step"] == "merge_train_land" }
    expect(try_node).to be_present
    expect(try_node["id"]).to eq(land_step.details["try_id"])
    expect(try_node.dig("on_failure", Steps::MergeTrainLand::BaseMoved::FAILURE_CODE)).to be_present
  end

  it "embeds bounded incremental-rebase failure branches in the chain_template" do
    train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
    workflow = described_class.instantiate(job: tip, artifacts: { "merge_train_id" => train.id })

    try_node = workflow.chain_template.find { |n| n["type"] == "try" && n["step"] == "merge_train_land" }
    branch = try_node.dig("on_failure", Steps::MergeTrainLand::BaseMoved::FAILURE_CODE)

    kinds = branch.map { |n| n["type"] == "step" ? n["kind"] : n["type"] }
    expect(kinds).to eq(%w[ merge_train_rebase merge_train_agent_rebase retry_until try ])

    retry_land = branch.last
    expect(retry_land).to include("type" => "try", "step" => "merge_train_land_after_rebase")
    expect(retry_land.dig("on_failure", Steps::MergeTrainLand::BaseMoved::FAILURE_CODE)).to be_present
  end

  describe ".after_success" do
    it "checks for a continuous-deploy trigger on the train's repository" do
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master")
      workflow = described_class.instantiate(job: tip, artifacts: { "merge_train_id" => train.id })

      stub_repository_content(repository, files: { SyrusYml::CONFIG_FILE => "deploy:\n  run: bin/deploy\n  mode: continuous\n" })

      expect { described_class.after_success(workflow) }.to have_enqueued_job(MaybeDeployJob).with(repository.id)
    end
  end
end
