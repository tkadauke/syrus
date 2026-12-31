require "rails_helper"
require "support/unlanding_feature"

RSpec.describe Unlanding::Create do
  let(:original) do
    Factories.job_record(state: "closed", closure_reason: "pr_merged", landed_sha: "landed")
  end
  let(:clone) { RepositoryBareClone.new(original.repository) }
  let(:git) { GitRunner.new }
  let(:unland_grader) do
    RepoGradePlan::Grader.new(
      name: "unland-smoke", display_name: nil, command: "bin/smoke", phases: %w[unland],
      description: nil, required: true, timeout_minutes: 5, when_files_changed: nil,
      junit_output: nil, failures: "strict", base_retry: nil, deps: [],
      metadata: { "target_label" => "//:grade/unland-smoke" }, capabilities: nil, resources: nil
    )
  end
  let(:grade_plan) do
    RepoGradePlan::Result.new(
      graders: [ unland_grader ], source: ".syrus.yml", note: nil,
      max_iterations: 1, rerun_only_failed: false
    )
  end
  let(:target_graph) { TargetGraph.new }

  before do
    enable_unlanding!
    LandedCommit.create!(landable: original, sha: "commit-a", kind: "implementation", position: 0)
    allow(clone).to receive_messages(path: Pathname.new("/tmp/repo.git"), sync!: true)
    allow(RepositoryBareClone).to receive(:new).and_return(clone)
    allow(clone).to receive(:read_from_default_branch).and_return(nil)
    allow(GitRunner).to receive(:new).and_return(git)
    allow(TargetGraph::Compiler).to receive(:compile).with(clone.path).and_return(target_graph)
    allow(TargetGraph::GradePlan).to receive(:for).with(workspace_path: clone.path, graph: target_graph).and_return(grade_plan)
    allow(target_graph).to receive(:affected)
      .with("//:grade/unland-smoke", changed_files: [ "app/models/example.rb" ])
      .and_return(TargetGraph::Selection.new(target: nil, affected: true, reason: "repo-wide"))
    allow(git).to receive(:run).with("rev-parse", "refs/heads/#{original.repository.default_branch}", anything).and_return("base\n")
    allow(git).to receive(:run).with("merge-base", "--is-ancestor", "commit-a", "base", anything).and_return("")
    allow(git).to receive(:run).with("rev-list", "--parents", "-n", "1", "commit-a", anything)
      .and_return("commit-a parent-a\n")
    allow(git).to receive(:run).with("diff-tree", "--no-commit-id", "--name-only", "-r", anything, anything)
      .and_return("app/models/example.rb\n")
    allow(WorkUnits::Launcher).to receive(:start!)
  end

  context "when the unlanding flag is off" do
    before { disable_unlanding! }

    it "refuses preflight without resolving commits" do
      expect(RepositoryBareClone).not_to receive(:new)

      expect { described_class.plan!(original: original) }.to raise_error(Unlanding::Eligibility::Disabled)
    end

    it "refuses creation without creating a rollback Job or Workflow" do
      expect(RepositoryBareClone).not_to receive(:new)

      jobs = Job.count
      workflows = Workflow.count

      expect { described_class.call!(original: original) }.to raise_error(Unlanding::Eligibility::Disabled)
      expect(Job.count).to eq(jobs)
      expect(Workflow.count).to eq(workflows)
    end

    it "does not stop an existing rollback from finishing" do
      rollback = Factories.job_record(rollback_of: original, state: "running")
      workflow = Workflows::Unland.instantiate(job: rollback)

      expect { Workflows::Unland.after_fail(workflow) }.not_to raise_error
      expect(rollback.reload).to be_failed
    end
  end

  it "creates a linked rollback Job without changing the original landing facts" do
    rollback = described_class.call!(original: original)

    expect(rollback.rollback_of).to eq(original)
    expect(rollback.workflows.last).to have_attributes(trigger_kind: "unland")
    expect(rollback.workflows.last.artifact("unland_commit_shas")).to eq([ "commit-a" ])
    expect(original.reload).to have_attributes(state: "closed", closure_reason: "pr_merged", landed_sha: "landed")
    expect(rollback.workflows.last.artifact("unland_plan")).to include(
      "subject" => original.slug, "files" => [ "app/models/example.rb" ]
    )
  end

  it "rejects a duplicate active rollback" do
    expect(described_class.plan!(original: original).commit_shas).to eq([ "commit-a" ])
    Factories.job_record(repository: original.repository, user: original.user, rollback_of: original, state: "running")

    expect { described_class.call!(original: original) }
      .to raise_error(described_class::Ineligible)
  end

  it "rejects a successfully landed rollback" do
    expect(described_class.plan!(original: original).commit_shas).to eq([ "commit-a" ])
    Factories.job_record(
      repository: original.repository, user: original.user, rollback_of: original,
      state: "closed", closure_reason: "pr_merged", landed_sha: "rollback-landed"
    )

    expect { described_class.call!(original: original) }
      .to raise_error(described_class::Ineligible)
  end

  it "rejects unverifiable landed ancestry" do
    expect(described_class.plan!(original: original).commit_shas).to eq([ "commit-a" ])
    allow(git).to receive(:run).with("merge-base", "--is-ancestor", "commit-a", "base", anything)
      .and_raise(GitRunner::GitError.new([], 1, "not ancestor"))

    expect { described_class.call!(original: original) }
      .to raise_error(described_class::Ineligible)
  end

  it "rejects merge commits whose rollback mainline is ambiguous" do
    expect(described_class.plan!(original: original).commit_shas).to eq([ "commit-a" ])
    allow(git).to receive(:run).with("rev-list", "--parents", "-n", "1", "commit-a", anything)
      .and_return("commit-a parent-a parent-b\n")

    expect { described_class.call!(original: original) }
      .to raise_error(described_class::Ineligible)
  end

  it "rejects a landing with no recorded commits" do
    expect(described_class.plan!(original: original).commit_shas).to eq([ "commit-a" ])
    LandedCommit.where(landable: original).delete_all

    expect { described_class.call!(original: original) }
      .to raise_error(described_class::Ineligible)
  end

  it "permits a fresh attempt after a failed rollback" do
    Factories.job_record(repository: original.repository, user: original.user, rollback_of: original, state: "failed")

    expect { described_class.call!(original: original) }.to change(original.rollback_jobs, :count).by(1)
  end

  it "rejects preflight when conditional unland graders do not match the reverted files" do
    expect(described_class.plan!(original: original).commit_shas).to eq([ "commit-a" ])
    allow(target_graph).to receive(:affected)
      .with("//:grade/unland-smoke", changed_files: [ "app/models/example.rb" ])
      .and_return(TargetGraph::Selection.new(target: nil, affected: false, reason: "no matching files changed"))

    expect { described_class.plan!(original: original) }
      .to raise_error(described_class::Ineligible)
  end

  context "with a landed Epic" do
    let(:epic) { Factories.epic(user: original.user, repository: original.repository, state: "done") }
    let!(:first) do
      Factories.job_record(
        user: original.user, repository: original.repository, epic: epic,
        state: "closed", closure_reason: "pr_merged", landed_sha: "first-landed"
      )
    end
    let!(:second) do
      Factories.job_record(
        user: original.user, repository: original.repository, epic: epic,
        state: "closed", closure_reason: "pr_merged", landed_sha: "second-landed"
      )
    end

    before do
      first.update_column(:epic_id, epic.id)
      second.update_column(:epic_id, epic.id)
      LandedCommit.create!(landable: first, sha: "first-commit", kind: "implementation", position: 0)
      LandedCommit.create!(landable: second, sha: "second-commit", kind: "implementation", position: 0)
      epic.update_column(:state, "done")
      epic.reload
      %w[first-commit second-commit].each do |sha|
        allow(git).to receive(:run).with("merge-base", "--is-ancestor", sha, "base", anything).and_return("")
        allow(git).to receive(:run).with("rev-list", "--parents", "-n", "1", sha, anything).and_return("#{sha} parent\n")
      end
    end

    it "plans and creates one coordinated rollback while preserving every child closure" do
      plan = described_class.plan!(original: epic)
      rollback = described_class.call!(original: epic)

      expect(plan.commit_shas).to eq(%w[first-commit second-commit])
      expect(plan.affected).to contain_exactly(epic.slug, first.slug, second.slug)
      expect(rollback).to have_attributes(rollback_epic: epic, rollback_of: nil)
      expect(rollback.workflows.last.artifact("unland_commit_shas")).to eq(%w[first-commit second-commit])
      expect(first.reload).to have_attributes(state: "closed", landed_sha: "first-landed")
      expect(second.reload).to have_attributes(state: "closed", landed_sha: "second-landed")

      rollback.update_columns(state: "closed", closure_reason: "pr_merged", landed_sha: "rollback-landed")
      expect(epic.unlanded_by).to eq(rollback)
      expect(first.reload.unlanded_by).to eq(rollback)
      expect { described_class.call!(original: first) }
        .to raise_error(described_class::Ineligible)
    end

    it "uses merge-train membership order and includes reconciliation without reverting unrelated history" do
      train = MergeTrain.create!(epic: epic, repository: epic.repository, base_branch: "main", state: "succeeded")
      MergeTrainMember.create!(merge_train: train, job: second, position: 0, state: "merged")
      MergeTrainMember.create!(merge_train: train, job: first, position: 1, state: "merged")
      LandedCommit.create!(landable: epic, sha: "reconcile", kind: "reconcile", position: 0)
      allow(git).to receive(:run).with("merge-base", "--is-ancestor", "reconcile", "base", anything).and_return("")
      allow(git).to receive(:run).with("rev-list", "--parents", "-n", "1", "reconcile", anything).and_return("reconcile parent\n")

      expect(described_class.plan!(original: epic).commit_shas)
        .to eq(%w[second-commit first-commit reconcile])
    end

    it "rejects partial landing and a previously reverted child before creating mutable work" do
      expect(described_class.plan!(original: epic).commit_shas).to include("second-commit")
      second.update!(state: "implemented", closure_reason: nil)
      expect { described_class.call!(original: epic) }.to raise_error(described_class::Ineligible)
      expect(epic.rollback_jobs).to be_empty

      second.update!(state: "closed", closure_reason: "pr_merged")
      expect(described_class.plan!(original: epic.reload).commit_shas).to include("second-commit")
      Factories.job_record(
        user: first.user, repository: first.repository, rollback_of: first,
        state: "closed", closure_reason: "pr_merged", landed_sha: "revert"
      )
      expect { described_class.call!(original: epic) }.to raise_error(described_class::Ineligible)
    end

    it "rejects shared commit ownership" do
      expect(described_class.plan!(original: epic).commit_shas).to include("second-commit")
      LandedCommit.where(landable: second).delete_all
      LandedCommit.create!(landable: second, sha: "first-commit", kind: "implementation", position: 0)

      expect { described_class.plan!(original: epic) }
        .to raise_error(described_class::Ineligible)
    end

    it "excludes intra-Epic stack links from downstream dependents" do
      JobDependency.create!(job: second, depends_on_job: first, source: "manual")
      external = Factories.job_record(user: first.user, repository: first.repository)
      JobDependency.create!(job: external, depends_on_job: second, source: "manual")
      expect(external.reload.epic_id).to be_nil
      expect(JobDependency.where(depends_on_job_id: [ first.id, second.id ]).pluck(:job_id)).to include(external.id)

      plan = described_class.plan!(original: epic)

      expect(plan.dependents).to eq([ external.slug ])
      expect(plan.dependents).not_to include(second.slug)
    end

    it "topologically orders multiple parents" do
      third = Factories.job_record(user: first.user, repository: first.repository, epic: epic, state: "closed", closure_reason: "pr_merged", landed_sha: "third-landed")
      fourth = Factories.job_record(user: first.user, repository: first.repository, epic: epic, state: "closed", closure_reason: "pr_merged", landed_sha: "fourth-landed")
      third.update_column(:epic_id, epic.id)
      fourth.update_column(:epic_id, epic.id)
      LandedCommit.create!(landable: third, sha: "third-commit", kind: "implementation", position: 0)
      LandedCommit.create!(landable: fourth, sha: "fourth-commit", kind: "implementation", position: 0)
      now = Time.current
      JobDependency.insert_all!([
        { job_id: third.id, depends_on_job_id: second.id, source: "manual", satisfaction_mode: "success", created_at: now, updated_at: now },
        { job_id: fourth.id, depends_on_job_id: first.id, source: "manual", satisfaction_mode: "success", created_at: now, updated_at: now },
        { job_id: fourth.id, depends_on_job_id: third.id, source: "manual", satisfaction_mode: "success", created_at: now, updated_at: now }
      ])
      %w[third-commit fourth-commit].each do |sha|
        allow(git).to receive(:run).with("merge-base", "--is-ancestor", sha, "base", anything).and_return("")
        allow(git).to receive(:run).with("rev-list", "--parents", "-n", "1", sha, anything).and_return("#{sha} parent\n")
      end

      expect(described_class.plan!(original: epic).commit_shas)
        .to eq(%w[first-commit second-commit third-commit fourth-commit])
    end

    it "blocks an individual child while its Epic rollback is active" do
      expect(described_class.plan!(original: first).commit_shas).to eq([ "first-commit" ])
      Factories.job_record(user: first.user, repository: first.repository, rollback_epic: epic, state: "running")

      expect { described_class.call!(original: first) }
        .to raise_error(described_class::Ineligible)
    end

    it "serializes Epic and child unlands on the same Epic row" do
      locked_ids = []
      allow_any_instance_of(Epic).to receive(:with_lock).and_wrap_original do |method, *args, &block|
        locked_ids << method.receiver.id
        method.call(*args, &block)
      end

      child_rollback = described_class.call!(original: first)
      expect(locked_ids).to include(epic.id)
      locked_ids.clear
      child_rollback.update!(state: "failed")
      described_class.call!(original: epic)

      expect(locked_ids).to include(epic.id)
    end
  end
end
