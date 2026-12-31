require "rails_helper"

RSpec.describe RebaseWorkflowSelector do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, issue_number: 1, branch_name: "syrus/feat-1") }

  # JobStackResolver#force_main! clears parent_job_id for jobs without
  # dependency records, so we set it via update_columns after creation
  # to bypass that callback.
  def open_child_job(parent:, issue_number:, branch: "syrus/child-#{SecureRandom.hex(4)}")
    child = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: issue_number,
      branch_name: branch,
      pr_number: issue_number * 10
    )
    child.update_columns(parent_job_id: parent.id)
    child
  end

  def create_rebase_work_unit(job:, kind: "rebase", workflow: nil, state: "running")
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: kind,
      state: state,
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow
    )
    unit.work_unit_members.create!(job: job, role: "primary")
    unit
  end

  describe ".stack_rebase?" do
    it "returns false when the job has no stack children" do
      expect(described_class.stack_rebase?(job)).to be false
    end

    it "returns true when the job has open, rebaseable stack children" do
      child = open_child_job(parent: job, issue_number: 2)

      expect(described_class.stack_rebase?(job)).to be true
    end

    it "returns true for a leaf child whose parent is also open" do
      child = open_child_job(parent: job, issue_number: 2)

      expect(described_class.stack_rebase?(child)).to be true
    end

    it "returns true for a leaf job whose parent is open with a branch" do
      leaf = open_child_job(parent: job, issue_number: 4)

      expect(described_class.stack_rebase?(leaf)).to be true
    end

    it "returns false for a leaf job whose parent is closed" do
      leaf = open_child_job(parent: job, issue_number: 5)
      job.update_columns(state: "closed", closure_reason: "pr_merged")

      expect(described_class.stack_rebase?(leaf)).to be false
    end

    it "returns false for a leaf job whose parent has no branch" do
      job.update_columns(branch_name: nil)
      leaf = open_child_job(parent: job, issue_number: 6)

      expect(described_class.stack_rebase?(leaf)).to be false
    end
  end

  describe ".instantiate" do
    it "instantiates a Rebase workflow for a standalone (non-stack) job" do
      workflow = described_class.instantiate(job: job)

      expect(workflow).to be_a(Workflow)
      expect(workflow.trigger_kind).to eq("rebase")
      expect(workflow.work_unit).to have_attributes(kind: "rebase", scope_type: "job", scope_id: job.id)
    end

    it "instantiates a StackRebase workflow when the job has open stack descendants" do
      open_child_job(parent: job, issue_number: 3)

      workflow = described_class.instantiate(job: job)

      expect(workflow).to be_a(Workflow)
      expect(workflow.trigger_kind).to eq("stack_rebase")
      expect(workflow.work_unit).to have_attributes(kind: "stack_rebase")
    end

    it "instantiates a StackRebase workflow for a leaf job with an open parent branch" do
      leaf = open_child_job(parent: job, issue_number: 7)

      workflow = described_class.instantiate(job: leaf)

      expect(workflow).to be_a(Workflow)
      expect(workflow.trigger_kind).to eq("stack_rebase")
      expect(workflow.work_unit).to have_attributes(kind: "stack_rebase")
    end
  end

  describe ".active_for_stack?" do
    it "returns false when there are no active rebase workflows for the stack" do
      expect(described_class.active_for_stack?(job)).to be false
    end

    it "ignores a running legacy rebase workflow without WorkUnit ownership" do
      workflow = Workflow.create!(job: job, trigger_kind: "rebase")
      workflow.update_columns(state: "running")

      expect(described_class.active_for_stack?(job)).to be false
      expect(described_class.active_for_jobs([ job ])).to be_empty
    end

    it "returns true when a related Job is owned by an active rebase WorkUnit with a terminal workflow" do
      workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "failed", finished_at: Time.current)
      create_rebase_work_unit(job: job, workflow: workflow)

      expect(described_class.active_for_stack?(job)).to be true
      expect(described_class.active_for_jobs([ job ])).to contain_exactly(workflow)
    end

    it "returns true when a related Job is owned by an active rebase WorkUnit before a workflow is linked" do
      create_rebase_work_unit(job: job, kind: "stack_rebase", workflow: nil)

      expect(described_class.active_for_stack?(job)).to be true
      expect(described_class.active_for_jobs([ job ])).to be_empty
    end

    it "ignores legacy rebase workflows" do
      workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "running")
      Step.create!(workflow: workflow, kind: "auto_rebase", position: 0)

      expect(described_class.active_for_stack?(job)).to be false
      expect(described_class.active_for_jobs([ job ])).to be_empty
    end

    it "ignores legacy stack-rebase workflows" do
      workflow = Workflow.create!(job: job, trigger_kind: "stack_rebase", state: "running")
      Step.create!(workflow: workflow, kind: "stack_auto_rebase", position: 0)

      expect(described_class.active_for_stack?(job)).to be false
      expect(described_class.active_for_jobs([ job ])).to be_empty
    end
  end

  describe ".active_merge_train_for_stack?" do
    it "returns false when no active merge train contains a related stack job" do
      expect(described_class.active_merge_train_for_stack?(job)).to be false
    end

    it "returns true when an active merge train contains the job" do
      epic = Factories.epic(user: user, repository: repository)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "main", state: "grading")
      MergeTrainMember.create!(merge_train: train, job: job, position: 0)

      expect(described_class.active_merge_train_for_stack?(job)).to be true
    end

    it "returns true when an active merge train contains a related parent job" do
      child = open_child_job(parent: job, issue_number: 8)
      epic = Factories.epic(user: user, repository: repository)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "main", state: "grading")
      MergeTrainMember.create!(merge_train: train, job: job, position: 0)

      expect(described_class.active_merge_train_for_stack?(child)).to be true
    end

    it "ignores terminal merge trains" do
      epic = Factories.epic(user: user, repository: repository)
      train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "main", state: "succeeded")
      MergeTrainMember.create!(merge_train: train, job: job, position: 0)

      expect(described_class.active_merge_train_for_stack?(job)).to be false
    end
  end

  describe ".active_in_repository" do
    it "returns no workflows when there are none active in the repository" do
      expect(described_class.active_in_repository(repository)).to be_empty
    end

    it "returns WorkUnit-owned rebase workflows in the given repository" do
      workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "failed", finished_at: Time.current)
      Step.create!(workflow: workflow, kind: "auto_rebase", position: 0)
      create_rebase_work_unit(job: job, workflow: workflow)

      result = described_class.active_in_repository(repository)

      expect(result).to include(workflow)
    end

    # Regression: three manually paused rebases held every repository rebase
    # slot for days, so no other PR could be rebased to land.
    it "does not count a blocked (paused) rebase against the repository's slots" do
      workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "queued")
      Step.create!(workflow: workflow, kind: "auto_rebase", position: 0)
      create_rebase_work_unit(job: job, workflow: workflow, state: "blocked")

      expect(described_class.active_in_repository(repository)).to be_empty
    end

    it "does not return legacy repository rebase workflows" do
      workflow = Workflow.create!(job: job, trigger_kind: "rebase", state: "running")
      Step.create!(workflow: workflow, kind: "auto_rebase", position: 0)

      expect(described_class.active_in_repository(repository)).to be_empty
    end

    it "excludes workflows from other repositories" do
      other_repo = Factories.repository(user: user)
      other_job = Factories.job_record(user: user, repository: other_repo, issue_number: 9)
      other_wf = Workflow.create!(job: other_job, trigger_kind: "rebase")
      other_wf.update_columns(state: "running")

      expect(described_class.active_in_repository(repository)).to be_empty
    end
  end
end
