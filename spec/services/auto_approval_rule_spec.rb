require "rails_helper"
require "tmpdir"
require "fileutils"

RSpec.describe AutoApprovalRule do
  let_it_be(:user) { Factories.user }
  # auto_merge_enabled so the landing-queue blockage check passes;
  # otherwise LandingQueueProcessor.try_land! refuses to dispatch
  # the AutoMerge workflow and the Job stays :approved instead of
  # progressing to :landing.
  let_it_be(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }

  around do |example|
    @data_root = Pathname.new(Dir.mktmpdir("syrus-data"))
    previous_root = ENV["SYRUS_DATA_ROOT"]
    ENV["SYRUS_DATA_ROOT"] = @data_root.to_s
    example.run
    ENV["SYRUS_DATA_ROOT"] = previous_root
    FileUtils.rm_rf(@data_root)
  end

  def write_bare_clone(repo, syrus_yml:)
    work_dir = Dir.mktmpdir("syrus-work")
    system("git", "init", "-q", "-b", "main", work_dir, exception: true)
    system("git", "-C", work_dir, "config", "user.email", "test@example.com", exception: true)
    system("git", "-C", work_dir, "config", "user.name", "Test", exception: true)
    File.write(File.join(work_dir, ".syrus.yml"), syrus_yml)
    system("git", "-C", work_dir, "add", ".", exception: true)
    system("git", "-C", work_dir, "commit", "-q", "-m", "init", exception: true)

    clone_path = RepositoryBareClone.path_for(repo)
    FileUtils.mkdir_p(clone_path.dirname)
    system("git", "clone", "-q", "--bare", work_dir, clone_path.to_s, exception: true)
    system("git", "--git-dir", clone_path.to_s, "remote", "set-url", "origin", repo.remote_url, exception: true)
  ensure
    FileUtils.rm_rf(work_dir) if work_dir
  end

  def build_grade_context(job)
    # The workflow must be in a terminal state so it doesn't count as
    # "active workflow" in LandingQueueProcessor#blockage_for. Setting
    # the grader step + run to :succeeded matches what a real
    # post-grade-success state would look like.
    workflow = Workflow.create!(job: job, trigger_kind: "initial",
                                 agent_provider: job.agent_provider, state: "succeeded")
    step = Step.create!(workflow: workflow, kind: "grade", state: "succeeded", position: 0)
    Run.create!(job: job, step: step, trigger_kind: workflow.trigger_kind, agent_provider: job.agent_provider, state: "succeeded")
    workflow.set_artifact!("grade_plan_source", ".syrus.yml")
    workflow.set_artifact!("grade_plan_repo_committed", true)
    step
  end

  def approvable_job(**attrs)
    # pr_number required so landing-queue blockage check passes (no
    # PR = no merge target). Same reasoning as auto_merge_enabled.
    Factories.job_record(**{ user: user, repository: repository, state: "queued",
                              pr_number: 100 + rand(10_000),
                              github_mergeable_state: "clean",
                              mergeability_checked_at: Time.current }.merge(attrs))
  end

  it "auto-approves, lands, AND dispatches a merge-train workflow when repo-committed graders pass" do
    # Epic#releases_jobs_for_execution? is true only when state is
    # in_progress / done. Otherwise blocked_by_epic_before_execution?
    # blocks landing-queue dispatch.
    epic = Factories.epic(user: user, repository: repository, auto_approve_mode: "if_graders_pass", state: "in_progress")
    job = approvable_job(epic: epic)
    step = build_grade_context(job)

    result = described_class.for(job).apply_after_grader_success!(step)

    expect(result).to be_approved
    expect(job.reload.state).to eq("landing")
    expect(job.approved_via).to eq("auto_rule")
    expect(job.approval_evidence).to eq(
      "rule" => "if_graders_pass",
      "source" => "Epic##{epic.number}",
      "grader_step_id" => step.id
    )
    expect(job.current_run.job_logs.last.chunk).to include("auto_approval: approved via if_graders_pass")
    # Regression: landing must instantiate the Epic's merge-train workflow
    # inline rather than leave the auto-approved Job stuck in :landing without
    # lifecycle-managed landing work.
    expect(job.workflows.where(trigger_kind: "merge_train").count).to eq(1)
  end

  # In the initial Workflow the grade loop runs before pr_open. Approving
  # there marked the Job implemented and approved with no PR; when pr_open
  # then failed, failure propagation skipped the approved Job and it waited on
  # a PR that would never exist. formal/SyrusModel/AutoApproval.lean.
  it "does not approve a Job that has no pull request yet" do
    repository.update!(auto_approve_mode: "if_graders_pass")
    job = approvable_job(pr_number: nil, state: "running")
    step = build_grade_context(job)

    result = described_class.for(job).apply_after_grader_success!(step)

    expect(result).not_to be_approved
    expect(result.reason).to eq("pull_request_missing")
    expect(job.reload.state).to eq("running")
  end

  it "approves when the initial Workflow succeeds after opening the pull request" do
    repository.update!(auto_approve_mode: "if_graders_pass")
    job = approvable_job(pr_number: nil, state: "running")
    step = build_grade_context(job)
    workflow = step.workflow
    workflow.update_columns(state: "running", finished_at: nil)
    described_class.for(job).apply_after_grader_success!(step)
    job.update!(pr_number: 4242)

    workflow.reload.succeed!
    workflow.save!

    expect(job.reload.state).to be_in(%w[approved landing])
    expect(job.approved_via).to eq("auto_rule")
    expect(job.approval_evidence).to include("grader_step_id" => step.id)
  end

  # A follow-up Workflow grades before it pushes: grader_collect fired the
  # rule while summarize_amend and push were still queued. A Job with an open
  # PR was approved (and sent to landing) before the graded commits reached
  # the PR. If the push then failed, failure propagation skipped the approved
  # Job (mark_failed only leaves :running), so it landed the PR head the
  # feedback was asking to change. Approval waits for the Workflow to finish;
  # its success re-evaluates the rule.
  describe "in a follow-up Workflow that grades before it pushes" do
    def feedback_workflow_graded(job)
      grade_loop_plan = RepoGradeLoopPlan::Result.new(format_configured: true, generate_configured: true, graders_configured: true, source: ".syrus.yml", note: nil)
      allow(RepoGradeLoopPlan).to receive(:for_job).and_return(grade_loop_plan)
      allow(RepoGradeLoopPlan).to receive(:from_syrus_yml).and_return(grade_loop_plan)
      allow(RepoAdversarialReviewPlan).to receive(:for_job).with(job)
        .and_return(RepoAdversarialReviewPlan::Result.new(rounds: 0, source: "none", note: "no .syrus.yml", criteria: []))
      stub_no_workflow_judges
      workflow = Workflows::PrFeedback.instantiate(job: job)
      workflow.update_columns(state: "running")
      workflow.set_artifact!("grade_plan_source", ".syrus.yml")
      workflow.set_artifact!("grade_plan_repo_committed", true)
      collect = workflow.steps.find_by!(kind: "grader_collect")
      workflow.steps.where("position <= ?", collect.position).update_all(state: "succeeded")
      Run.create!(job: job, step: collect, trigger_kind: workflow.trigger_kind, agent_provider: job.agent_provider, state: "succeeded")
      collect.reload
    end

    it "does not approve while the Workflow still has steps to run" do
      repository.update!(auto_approve_mode: "if_graders_pass")
      job = approvable_job(state: "running")
      collect = feedback_workflow_graded(job)
      expect(collect.workflow.steps.find_by!(kind: "push")).to be_queued

      result = described_class.for(job).apply_after_grader_success!(collect)

      expect(result).not_to be_approved
      expect(result.reason).to eq("workflow_steps_remaining")
      expect(job.reload.state).to eq("running")
    end

    it "approves once the Workflow has pushed and succeeded" do
      repository.update!(auto_approve_mode: "if_graders_pass")
      job = approvable_job(state: "running")
      collect = feedback_workflow_graded(job)
      workflow = collect.workflow
      described_class.for(job).apply_after_grader_success!(collect)

      workflow.steps.where.not(state: "succeeded").update_all(state: "succeeded")
      workflow.reload.succeed!
      workflow.save!

      expect(job.reload.state).to be_in(%w[approved landing])
      expect(job.approval_evidence).to include("grader_step_id" => collect.id)
    end
  end

  it "auto-approves cron jobs from the originating ScheduledTasks::Task rule" do
    task = ScheduledTasks::Task.create!(
      user: user,
      repository: repository,
      name: "Daily intake",
      prompt: "Ingest issues.",
      kind: "cron",
      cron_expression: "0 9 * * *",
      pr_pileup_policy: "skip",
      auto_approve_mode: "if_graders_pass"
    )
    job = approvable_job(kind: "cron", issue_number: nil, scheduled_task_id: task.id)
    step = build_grade_context(job)

    described_class.for(job).apply_after_grader_success!(step)

    expect(job.reload.state).to eq("landing")
    expect(job.approval_evidence["source"]).to eq("scheduled_tasks##{task.id}")
    expect(job.workflows.where(trigger_kind: "auto_merge").count).to eq(1)
  end

  it "lands auto-approved cron jobs even when .syrus.yml requires owner approval" do
    write_bare_clone(repository, syrus_yml: <<~YAML)
      approval:
        job:
          required:
            owner: true
    YAML
    task = ScheduledTasks::Task.create!(
      user: user,
      repository: repository,
      name: "Log sift",
      prompt: "Sift through logs and fix things.",
      kind: "cron",
      cron_expression: "0 9 * * *",
      pr_pileup_policy: "skip",
      auto_approve_mode: "if_graders_pass"
    )
    job = approvable_job(kind: "cron", issue_number: nil, scheduled_task_id: task.id)
    step = build_grade_context(job)

    result = described_class.for(job).apply_after_grader_success!(step)

    expect(result).to be_approved
    expect(job.reload.state).to eq("landing")
    expect(job.approved_via).to eq("auto_rule")
    expect(job.job_approvals).to be_empty
    expect(job.workflows.where(trigger_kind: "auto_merge").count).to eq(1)
  end

  it "resolves ScheduledTasks::Task before Epic before repository before user before never" do
    epic = Factories.epic(user: user, repository: repository, auto_approve_mode: "if_graders_pass")
    task = ScheduledTasks::Task.create!(
      user: user,
      repository: repository,
      name: "Daily intake",
      prompt: "Ingest issues.",
      kind: "cron",
      cron_expression: "0 9 * * *",
      pr_pileup_policy: "skip",
      auto_approve_mode: "if_graders_pass_and_tagged_safe"
    )
    user.update!(auto_approve_mode: "if_graders_pass")
    repository.update!(auto_approve_mode: "if_graders_pass_and_tagged_safe")

    cron_job = approvable_job(kind: "cron", issue_number: nil, scheduled_task_id: task.id, epic: epic)
    expect(described_class.for(cron_job).resolved_mode).to eq([ "if_graders_pass_and_tagged_safe", "scheduled_tasks##{task.id}" ])

    epic_job = approvable_job(issue_number: 43, epic: epic)
    expect(described_class.for(epic_job).resolved_mode).to eq([ "if_graders_pass", "Epic##{epic.number}" ])

    epic.update!(auto_approve_mode: "never")
    expect(described_class.for(epic_job.reload).resolved_mode).to eq([ "if_graders_pass_and_tagged_safe", "Repository##{repository.id}" ])

    repository.update!(auto_approve_mode: "never")
    expect(described_class.for(epic_job.reload).resolved_mode).to eq([ "if_graders_pass", "User##{user.id}" ])

    user.update!(auto_approve_mode: "never")
    expect(described_class.for(epic_job.reload).resolved_mode).to eq([ "never", nil ])
  end

  it "does not approve when the grader source changed during the run" do
    epic = Factories.epic(user: user, repository: repository, auto_approve_mode: "if_graders_pass")
    job = approvable_job(epic: epic)
    step = build_grade_context(job)
    step.workflow.set_artifact!("grade_plan_repo_committed", false)

    result = described_class.for(job).apply_after_grader_success!(step)

    expect(result).not_to be_approved
    expect(result.reason).to eq("grader_not_repo_committed")
    expect(job.reload.state).to eq("queued")
    expect(job.approved_via).to be_nil
  end

  # Regression: when an auto_merge prerequisite is missing
  # (repository.auto_merge_enabled = false, archived repo, etc.) the
  # rule used to call @job.land! unconditionally — leaving the Job
  # stuck in :landing without an AutoMerge workflow, jamming the
  # landing queue. Now the Job correctly stays in :approved;
  # LandingQueueProcessor's recurring tick will pick it up if/when
  # the blockage clears.
  it "stays in :approved (no stuck :landing) when the AutoMerge prerequisites aren't met" do
    repository.update!(auto_merge_enabled: false)
    epic = Factories.epic(user: user, repository: repository, auto_approve_mode: "if_graders_pass")
    job = approvable_job(epic: epic)
    step = build_grade_context(job)

    result = described_class.for(job).apply_after_grader_success!(step)

    expect(result).to be_approved
    expect(job.reload.state).to eq("approved")
    expect(job.approved_via).to eq("auto_rule")
    expect(job.workflows.where(trigger_kind: "auto_merge")).to be_empty
  end

  it "requires a safe tag for if_graders_pass_and_tagged_safe" do
    epic = Factories.epic(user: user, repository: repository, auto_approve_mode: "if_graders_pass_and_tagged_safe", state: "in_progress")
    job = approvable_job(epic: epic)
    step = build_grade_context(job)

    result = described_class.for(job).apply_after_grader_success!(step)

    expect(result.reason).to eq("safe_tag_missing")
    expect(job.reload.state).to eq("queued")

    job.tags << Factories.tag(user: user, name: "safe")
    described_class.for(job).apply_after_grader_success!(step)

    expect(job.reload.state).to eq("landing")
  end

  # NY56 (B): a visual review that approved without usable screenshots leaves
  # a soft warning. While it stands, no rule approves the Job: a person has to
  # look, by approving it themselves or by dismissing the warning.
  # formal/SyrusModel/VisualReviewEvidence.lean.
  describe "while a visual-review evidence warning is pending" do
    def evidence_warning!(job, step, state: "pending")
      WorkflowWarning.create!(
        job: job, workflow: step.workflow, step: step,
        kind: VisualReviewEvidenceGuard::WARNING_KIND,
        title: "Visual review completed with blocked evidence", severity: "medium", state: state
      )
    end

    it "declines to approve" do
      repository.update!(auto_approve_mode: "if_graders_pass")
      job = approvable_job
      step = build_grade_context(job)
      evidence_warning!(job, step)

      result = described_class.for(job).apply_after_grader_success!(step)

      expect(result).not_to be_approved
      expect(result.reason).to eq("evidence_warning_pending")
      expect(job.reload.approved_via).to be_nil
    end

    it "approves once the warning is dismissed" do
      repository.update!(auto_approve_mode: "if_graders_pass")
      job = approvable_job
      step = build_grade_context(job)
      evidence_warning!(job, step).dismiss!

      result = described_class.for(job).apply_after_grader_success!(step)

      expect(result).to be_approved
      expect(job.reload.approved_via).to eq("auto_rule")
    end
  end
end
