require "rails_helper"

RSpec.describe EpicRestackPlan do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let(:epic) { Factories.epic(user: user, repository: repository) }

  def child(issue_number:, state: "approved", branch: "syrus/issue-#{issue_number}", pr: issue_number, **attrs)
    Factories.job_record(**{
      user: user,
      repository: repository,
      epic: epic,
      issue_number: issue_number,
      state: state,
      branch_name: branch,
      pr_number: pr
    }.merge(attrs))
  end

  it "orders open child branches topologically and reports target bases" do
    root = child(issue_number: 11)
    middle = child(issue_number: 12)
    leaf = child(issue_number: 13, commits_behind_base: 2)
    JobDependency.create!(job: middle, depends_on_job: root, source: "manual")
    JobDependency.create!(job: leaf, depends_on_job: middle, source: "manual")

    plan = described_class.for(epic)
    order = plan.fetch("branch_order")

    expect(order.map { |entry| entry.fetch("job_id") }).to eq([ root.id, middle.id, leaf.id ])
    expect(order.map { |entry| entry.fetch("target_base") }).to eq([
      repository.default_branch,
      root.branch_name,
      middle.branch_name
    ])
    expect(order.last).to include("commits_behind" => 2, "pr_number" => 13)
    expect(plan.fetch("actions").map { |entry| entry.fetch("job_id") }).to eq([ middle.id, leaf.id ])
    expect(plan.fetch("actions").map { |entry| entry.fetch("repair_reasons") }).to eq([
      [ "parent_metadata" ],
      [ "parent_metadata", "behind_base" ]
    ])
    expect(plan.fetch("skipped_nodes")).to be_empty
  end

  it "keeps a clean stack in branch_order but reports zero actionable repairs" do
    root = child(issue_number: 14, commits_behind_base: 0, mergeability_base_ref: repository.default_branch)
    middle = child(issue_number: 15, parent_job: root, commits_behind_base: 0, mergeability_base_ref: root.branch_name)
    leaf = child(issue_number: 16, parent_job: middle, commits_behind_base: 0, mergeability_base_ref: middle.branch_name)
    JobDependency.create!(job: middle, depends_on_job: root, source: "manual")
    JobDependency.create!(job: leaf, depends_on_job: middle, source: "manual")

    plan = described_class.for(epic)

    expect(plan.fetch("branch_order").map { |entry| entry.fetch("job_id") }).to eq([ root.id, middle.id, leaf.id ])
    expect(plan.fetch("branch_order").flat_map { |entry| entry.fetch("repair_reasons") }).to be_empty
    expect(plan.fetch("actions")).to be_empty
    expect(plan.fetch("expected_landing_impact")).to eq("no open child PR branches need restacking")
  end

  it "reports only the minimal mis-stacked branch as actionable" do
    root = child(issue_number: 17, commits_behind_base: 0, mergeability_base_ref: repository.default_branch)
    child_job = child(issue_number: 18, commits_behind_base: 0, mergeability_base_ref: root.branch_name)
    JobDependency.create!(job: child_job, depends_on_job: root, source: "manual")

    plan = described_class.for(epic)

    expect(plan.fetch("branch_order").map { |entry| entry.fetch("job_id") }).to eq([ root.id, child_job.id ])
    expect(plan.fetch("actions").map { |entry| entry.fetch("job_id") }).to eq([ child_job.id ])
    expect(plan.fetch("actions").first.fetch("repair_reasons")).to eq([ "parent_metadata" ])
    expect(plan.fetch("expected_landing_impact")).to eq("updates stack parents to dependency topology and dispatches 1 rebase root(s)")
  end

  it "skips blocked, merged, missing-PR, fan-in, and blocked descendant nodes conservatively" do
    root = child(issue_number: 21)
    merged = child(issue_number: 22, state: "closed", closure_reason: "pr_merged")
    missing_pr = child(issue_number: 23, pr: nil)
    fan_in = child(issue_number: 24)
    descendant = child(issue_number: 25)
    blocked = child(issue_number: 26, state: "blocked_by_epic")
    Factories.legacy_job_dependency(job: fan_in, depends_on_job: root)
    Factories.legacy_job_dependency(job: fan_in, depends_on_job: missing_pr)
    JobDependency.create!(job: descendant, depends_on_job: fan_in, source: "manual")

    plan = described_class.for(epic)

    expect(plan.fetch("branch_order").map { |entry| entry.fetch("job_id") }).to eq([ root.id ])
    expect(plan.fetch("skipped_nodes").map { |entry| [ entry.fetch("job_id"), entry.fetch("reason") ] }).to include(
      [ merged.id, "merged" ],
      [ missing_pr.id, "missing_pr" ],
      [ fan_in.id, "fan_in_dependency" ],
      [ descendant.id, "dependency_not_restacked" ],
      [ blocked.id, "blocked" ]
    )
  end

  it "plans dependent Epics as one stack while preserving the upstream tail base" do
    allow(Feature).to receive(:early_epic_dependency_execution_enabled?).and_return(true)
    downstream = Factories.epic(user: user, repository: repository, epic_dependency_policy: "linear")
    leaf_epic = Factories.epic(user: user, repository: repository, epic_dependency_policy: "linear")
    EpicDependency.create!(epic: downstream, depends_on_epic: epic)
    EpicDependency.create!(epic: leaf_epic, depends_on_epic: downstream)
    upstream_tail = child(issue_number: 31, mergeability_base_ref: repository.default_branch)
    downstream_root = Factories.job_record(
      user: user, repository: repository, epic: downstream, issue_number: 32,
      branch_name: "syrus/issue-32", pr_number: 32, parent_job: upstream_tail,
      mergeability_base_ref: upstream_tail.branch_name
    )
    leaf_root = Factories.job_record(
      user: user, repository: repository, epic: leaf_epic, issue_number: 33,
      branch_name: "syrus/issue-33", pr_number: 33, parent_job: downstream_root,
      mergeability_base_ref: downstream_root.branch_name
    )
    JobDependency.create!(job: downstream_root, depends_on_job: upstream_tail, source: "manual")
    JobDependency.create!(job: leaf_root, depends_on_job: downstream_root, source: "manual")

    expect(described_class.for(epic).fetch("branch_order").map { |entry| [ entry["job_id"], entry["target_base"] ] }).to eq([
      [ upstream_tail.id, repository.default_branch ],
      [ downstream_root.id, upstream_tail.branch_name ],
      [ leaf_root.id, downstream_root.branch_name ]
    ])
    downstream_plan = described_class.for(downstream)
    expect(downstream_plan.fetch("branch_order").map { |entry| entry["job_id"] }).to eq([
      downstream_root.id, leaf_root.id
    ])
    downstream_entry = downstream_plan.fetch("branch_order").first
    expect(downstream_entry).to include(
      "target_base" => upstream_tail.branch_name,
      "target_parent_job_id" => upstream_tail.id,
      "repair_reasons" => []
    )
  end

  it "repairs a downstream root whose cross-Epic parent metadata is missing" do
    allow(Feature).to receive(:early_epic_dependency_execution_enabled?).and_return(true)
    downstream = Factories.epic(user: user, repository: repository, epic_dependency_policy: "linear")
    EpicDependency.create!(epic: downstream, depends_on_epic: epic)
    upstream_tail = child(issue_number: 34, mergeability_base_ref: repository.default_branch)
    downstream_root = Factories.job_record(
      user: user, repository: repository, epic: downstream, issue_number: 35,
      branch_name: "syrus/issue-35", pr_number: 35, mergeability_base_ref: repository.default_branch
    )

    plan = described_class.for(epic)
    entry = plan.fetch("branch_order").find { |candidate| candidate.fetch("job_id") == downstream_root.id }

    expect(entry).to include(
      "target_base" => upstream_tail.branch_name,
      "target_parent_job_id" => upstream_tail.id,
      "repair_reasons" => [ "parent_metadata", "base_ref" ]
    )
  end
end
