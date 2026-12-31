require "rails_helper"

RSpec.describe MainGraderWorkflowJob do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user) }
  let(:sha) { "abc123def456" }


  it "holds the schedule while a repository configuration issue is open" do
    RepositoryConfigIssue.open!(repository, kind: "base_branch_missing", evidence: { branch: repository.default_branch })
    allow(Probes::BaseBranchExists).to receive(:call).and_return(Probes::Result.new(probe: :base_branch_exists, status: :failed, code: :base_branch_missing))

    expect { described_class.perform_now(repository.id, sha) }.not_to change(Job, :count)
  end

  it "resumes the schedule once the issue's probe passes" do
    RepositoryConfigIssue.open!(repository, kind: "base_branch_missing", evidence: { branch: repository.default_branch })
    allow(Probes::BaseBranchExists).to receive(:call).and_return(Probes::Result.new(probe: :base_branch_exists, status: :passed))

    expect { described_class.perform_now(repository.id, sha) }.to change(Job, :count).by(1)
  end

  it "creates a main_grader Job with the correct attributes" do
    expect {
      described_class.perform_now(repository.id, sha)
    }.to change(Job, :count).by(1)

    job = Job.last
    expect(job.kind).to eq("main_grader")
    expect(job.repository).to eq(repository)
    expect(job.user).to eq(user)
    expect(job.issue_title).to eq("main_grader: abc123de")
  end

  it "creates a main_grader Workflow with the SHA artifact" do
    expect {
      described_class.perform_now(repository.id, sha)
    }.to change(Workflow, :count).by(1)

    workflow = Workflow.last
    expect(workflow.trigger_kind).to eq("main_grader")
    expect(workflow.work_unit).to be_present
    expect(workflow.artifact("main_sha")).to eq(sha)
  end

  it "stores the previous main SHA artifact when provided" do
    described_class.perform_now(repository.id, sha, previous_main_sha: "oldmain123")

    workflow = Workflow.last
    expect(workflow.artifact("main_sha")).to eq(sha)
    expect(workflow.artifact("previous_main_sha")).to eq("oldmain123")
  end

  it "stores an explicit base branch artifact when provided" do
    described_class.perform_now(repository.id, sha, base_branch: "main")

    workflow = Workflow.last
    expect(workflow.artifact("main_sha")).to eq(sha)
    expect(workflow.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)).to eq("main")
  end

  it "materializes prepare → builder_fanout → grader_fanout → grader_collect steps" do
    described_class.perform_now(repository.id, sha)

    step_kinds = Workflow.last.steps.order(:position).pluck(:kind)
    required = %w[ prepare builder_fanout grader_fanout grader_collect ]
    expect(step_kinds.select { |kind| required.include?(kind) }).to eq(required)
  end

  it "starts the workflow through the work unit launcher" do
    described_class.perform_now(repository.id, sha)

    workflow = repository.jobs.find_by!(kind: "main_grader").workflows.sole
    expect(workflow.work_unit).to be_present
    expect(workflow.first_step.runs).to be_present
  end

  describe "past the stale-intake threshold" do
    it "never reaches classification or an Epic and leaves the infrastructure Workflow and WorkUnit untouched" do
      described_class.perform_now(repository.id, sha)
      job = Job.find_by!(repository: repository, kind: "main_grader")
      workflow = job.workflows.first
      job.update_columns(
        state: "triaging", triaging_reason: "classifier_pending",
        created_at: 30.minutes.ago, updated_at: 30.minutes.ago
      )
      epic = Factories.epic(user: user, repository: repository, title: "Main grading")
      work_units = WorkUnit.where(id: WorkUnitMember.where(job_id: job.id).select(:work_unit_id))
      snapshot = lambda do
        [
          workflow.reload.attributes,
          workflow.steps.order(:id).map(&:attributes),
          work_units.order(:id).map(&:attributes)
        ]
      end
      before_state = snapshot.call
      expect(work_units).to be_present

      result = WorkEngine::Reconciler.call(source: "main_grader_spec", job_id: job.id)
      result.repair_plans.select(&:auto_executable).each do |plan|
        next unless plan.action == "reclassify_stalled_intake"

        WorkEngine::RepairExecutor::Policies::Base.for(plan.action).new(plan: plan, now: Time.current).execute
      end

      expect(result.issues.map(&:kind)).not_to include("stalled_classifier_pending_job")
      expect(result.repair_plans.map(&:action)).not_to include("reclassify_stalled_intake")
      expect(ClassifyIssueJob).not_to have_been_enqueued
      expect(JobClassificationAttempt.where(job_id: job.id)).to be_empty
      expect(job.reload.epic_id).to be_nil
      expect(snapshot.call).to eq(before_state)
      expect { job.update!(epic: epic) }.to raise_error(ActiveRecord::RecordInvalid)
    end
  end

  it "does not record last_graded_sha before the grader workflow settles" do
    described_class.perform_now(repository.id, sha)
    expect(repository.reload.last_graded_sha).to be_nil
  end

  it "returns early when the repository does not exist" do
    expect {
      described_class.perform_now(0, sha)
    }.not_to change(Job, :count)
  end

  it "returns early for archived repositories" do
    repository.archive!

    expect {
      described_class.perform_now(repository.id, sha)
    }.not_to change(Job, :count)
  end

  it "skips creation when an open main_grader job already exists for the same SHA" do
    Factories.job_record(
      user: user,
      repository: repository,
      kind: "main_grader",
      issue_title: "main_grader:#{sha}",
      issue_number: nil
    )

    expect {
      described_class.perform_now(repository.id, sha)
    }.not_to change(Job, :count)
  end

  it "skips creation when an open main_grader job exists for a different SHA" do
    Factories.job_record(
      user: user,
      repository: repository,
      kind: "main_grader",
      issue_title: "main_grader:oldsha",
      issue_number: nil
    )

    expect {
      described_class.perform_now(repository.id, sha)
    }.not_to change(Job, :count)
  end

  it "does not update last_graded_sha when skipping due to an active grading job" do
    repository.update_columns(last_graded_sha: "previoussha")
    Factories.job_record(
      user: user,
      repository: repository,
      kind: "main_grader",
      issue_title: "main_grader:oldsha",
      issue_number: nil
    )

    described_class.perform_now(repository.id, sha)
    expect(repository.reload.last_graded_sha).to eq("previoussha")
  end

  it "skips creation while a main branch repair job is active for the same SHA" do
    Factories.job_record(
      user: user,
      repository: repository,
      kind: "direct",
      system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
      issue_title: Job::MAIN_BRANCH_REPAIR_TITLE,
      issue_body: "Main branch health is broken.\nCommit: #{sha}\n",
      issue_number: nil
    )

    expect {
      described_class.perform_now(repository.id, sha)
    }.not_to change(Job, :count)

    expect(Workflow.where(trigger_kind: "main_grader")).to be_empty
  end

  it "allows creation while only stale main branch repair jobs are active" do
    Factories.job_record(
      user: user,
      repository: repository,
      kind: "direct",
      system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
      issue_title: Job::MAIN_BRANCH_REPAIR_TITLE,
      issue_body: "Main branch health is broken.\nCommit: 111123def456\n",
      issue_number: nil
    )

    expect {
      described_class.perform_now(repository.id, sha)
    }.to change(Job, :count).by(1)

    expect(Workflow.where(trigger_kind: "main_grader").sole.first_step.runs).to be_present
  end

  it "keeps legacy repair jobs without a target SHA blocking main grading" do
    Factories.job_record(
      user: user,
      repository: repository,
      kind: "direct",
      system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
      issue_title: Job::MAIN_BRANCH_REPAIR_TITLE,
      issue_body: "Main branch health is broken.",
      issue_number: nil
    )

    expect {
      described_class.perform_now(repository.id, sha)
    }.not_to change(Job, :count)

    expect(Workflow.where(trigger_kind: "main_grader")).to be_empty
  end

  it "allows creation after a main branch repair job has closed" do
    repair = Factories.job_record(
      user: user,
      repository: repository,
      kind: "direct",
      system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
      issue_title: Job::MAIN_BRANCH_REPAIR_TITLE,
      issue_number: nil
    )
    repair.update_columns(state: "closed", finished_at: Time.current)

    expect {
      described_class.perform_now(repository.id, sha)
    }.to change(Job, :count).by(1)
  end

  it "creates a new workflow when a closed main_grader job exists for the same SHA" do
    closed_job = Factories.job_record(
      user: user,
      repository: repository,
      kind: "main_grader",
      issue_title: "main_grader:#{sha}",
      issue_number: nil
    )
    closed_job.update_columns(state: "closed", finished_at: Time.current)

    expect {
      described_class.perform_now(repository.id, sha)
    }.to change(Job, :count).by(1)
  end

  it "skips creation when a conclusive grader result already exists for the SHA" do
    MainBranchHealth::HealthCheck.record_grader_workflow(repository: repository, sha: sha, grader_health: "healthy")

    expect {
      described_class.perform_now(repository.id, sha)
    }.not_to change(Job, :count)

    expect(Workflow.where(trigger_kind: "main_grader")).to be_empty
  end

  it "allows creation when the only prior grader result for the SHA is unknown" do
    MainBranchHealth::HealthCheck.record_grader_workflow(repository: repository, sha: sha, grader_health: "unknown")

    expect {
      described_class.perform_now(repository.id, sha)
    }.to change(Job, :count).by(1)
  end
end
