require "rails_helper"
require "tmpdir"

RSpec.describe Steps::LandingFix, :ci_only do
  let_it_be(:user)       { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job)        { Factories.job(repository: repository, issue_number: 42, pr_number: 17, branch_name: "syrus/issue-42-1") }
  let(:workflow)   { Workflows::AutoMerge.instantiate(job: job) }
  let(:step)       { landing_fix_step }
  let(:run)        { step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider, iteration: step.iteration) }
  let(:handler)    { described_class.new(run) }

  around do |ex|
    Dir.mktmpdir("syrus-landing-fix") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
    allow(handler).to receive(:workspace).and_return(fake_ws)
    allow(handler).to receive(:run_agent)
    allow(handler).to receive(:commit_agent_changes)
    allow(handler).to receive(:assert_branch_history_intact!)
    allow(handler).to receive(:diff_against_default).and_return("diff --git a/app.rb b/app.rb\n+ok")
    allow(handler).to receive(:diff_against_sha).and_return("diff --git a/app.rb b/app.rb\n+ok")
    allow(handler).to receive(:head_sha).and_return("def456")
    allow(handler).to receive(:recent_branch_commits).and_return([
      { sha: "abcdef123456", subject: "Fix dashboard state" }
    ])

    stub_issue(job)
  end

  def stub_issue(subject_job)
    stub_request(:get, "https://api.github.com/repos/#{subject_job.repository.slug}/issues/#{subject_job.issue_number}")
      .to_return(body: { title: "Keep dashboard honest", body: "Run final checks after rebasing." }.to_json, headers: { "Content-Type" => "application/json" })
  end

  it "builds and persists the landing fix prompt" do
    handler.call

    expect(run.reload.prompt).to include("final merge-readiness pass")
    expect(run.prompt).to include("acme/widgets#17")
    expect(run.prompt).to include("Keep dashboard honest")
    expect(run.prompt).to include("abcdef1 Fix dashboard state")
  end

  it "includes Epic context in the landing fix prompt" do
    epic = Factories.epic(
      user: user,
      repository: repository,
      title: "Syrus CLI and test planning",
      description: "Keep landing repairs scoped to the current child Job."
    )
    job.update!(epic: epic)

    handler.call

    expect(run.reload.prompt).to include("#{epic.slug}: Syrus CLI and test planning")
    expect(run.prompt).to include("Do not implement the entire Epic")
  end

  it "uses external PR metadata in the prompt when repairing a same-repository external PR" do
    external_job = Job.create!(
      user: user,
      owner_user: user,
      repository: repository,
      kind: "external_pr",
      issue_number: nil,
      external_pr_number: 99,
      state: "implemented"
    )
    external_workflow = Workflow.create!(
      job: external_job,
      trigger_kind: "external_pr_merge",
      agent_provider: external_job.agent_provider,
      chain_template: []
    )
    external_workflow.set_artifact!("external_pr_head_ref", "contributor-branch")
    external_step = Step.create!(
      workflow: external_workflow,
      kind: "landing_fix",
      position: 3,
      iteration: 2,
      loop_id: SecureRandom.uuid
    )
    external_run = external_step.runs.create!(
      job: external_job,
      trigger_kind: external_workflow.trigger_kind,
      agent_provider: external_workflow.agent_provider,
      iteration: external_step.iteration
    )
    external_handler = described_class.new(external_run)
    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
    allow(external_handler).to receive(:workspace).and_return(fake_ws)
    allow(external_handler).to receive(:run_agent)
    allow(external_handler).to receive(:commit_agent_changes)
    allow(external_handler).to receive(:assert_branch_history_intact!)
    allow(external_handler).to receive(:diff_against_default).and_return("diff --git a/app.rb b/app.rb\n+ok")
    allow(external_handler).to receive(:diff_against_sha).and_return("diff --git a/app.rb b/app.rb\n+ok")
    allow(external_handler).to receive(:head_sha).and_return("def456")
    allow(external_handler).to receive(:recent_branch_commits).and_return([])

    external_handler.call

    expect(external_run.reload.prompt).to include("acme/widgets#99")
    expect(external_run.prompt).to include("contributor-branch")
  end


  it "appends recorded grade failure feedback to the prompt" do
    workflow.set_artifact!("iterations", [
      [
        {
          "name" => "rspec",
          "required" => true,
          "status" => "failed",
          "exit_code" => 1,
          "output" => "expected green but got red"
        }
      ]
    ])

    handler.call

    expect(run.reload.prompt).to include("The previous iteration's quality graders flagged issues")
    expect(run.prompt).to include("rspec")
    expect(run.prompt).to include("expected green but got red")
  end

  it "commits through the shared agentic change path and captures the diff", :ci_only do
    expect(handler).to receive(:commit_agent_changes).with("Syrus pre-merge fix")
    expect(handler).to receive(:assert_branch_history_intact!)

    handler.call

    expect(run.reload.agent_diff).to eq("diff --git a/app.rb b/app.rb\n+ok")
    expect(run.head_sha).to eq("def456")
    expect(step.reload.details.dig("landing_repair_outcome", "outcome")).to eq("committed_repair")
  end

  it "treats no-op repairs as successful so the landing grader loop can recheck" do
    allow(handler).to receive(:diff_against_default).and_return("diff --git a/app.rb b/app.rb\n+existing")
    allow(handler).to receive(:diff_against_sha).and_return("")

    expect { handler.call }.not_to raise_error

    expect(run.reload.agent_diff).to be_nil
    expect(step.reload.details.dig("landing_repair_outcome", "outcome")).to eq("inconclusive_no_op")
  end

  it "does not fail a no-op repair when the agent confirmed the failing graders were not caused by code via report_main_concern" do
    allow(handler).to receive(:diff_against_default).and_return("diff --git a/app.rb b/app.rb\n+existing")
    allow(handler).to receive(:diff_against_sha).and_return("")
    MainBranchHealth::ConcernReport.create!(
      repository: repository,
      job: job,
      workflow: workflow,
      run: run,
      reason: "required graders failed with worker_died; reran both in isolation against the exact commit and they passed",
      failing_tests: [ "spec/models/widget_spec.rb" ]
    )

    expect { handler.call }.not_to raise_error

    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include(
      "no changes were needed -- report_main_concern was filed for this repair lineage"
    )
    expect(step.reload.details.dig("landing_repair_outcome", "outcome")).to eq("inconclusive_no_op")
    expect(step.details.dig("landing_repair_outcome", "evidence")).to include(
      "reason" => "reported_main_concern_pending_equivalent_rerun",
      "repair_head_sha" => "def456",
      "report_ids" => [ MainBranchHealth::ConcernReport.last.id ]
    )
  end

  it "treats a later no-op repair as successful when an earlier landing_fix iteration reported the same main concern", ci_only: false do
    step.update!(iteration: 3)
    prior_step = Step.create!(
      workflow: workflow,
      kind: "landing_fix",
      position: step.position - 1,
      iteration: 2,
      loop_id: step.loop_id
    )
    prior_run = prior_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      iteration: prior_step.iteration
    )
    MainBranchHealth::ConcernReport.create!(
      repository: repository,
      job: job,
      workflow: workflow,
      run: prior_run,
      reason: "required graders reproduce on the base branch and are unrelated to this landing attempt",
      failing_tests: [ "spec/models/widget_spec.rb" ]
    )
    run.create_provider_session!(
      provider: run.agent_provider,
      session_id: "resumed-background-wait",
      transcript_jsonl: [
        {
          "type" => "assistant",
          "message" => {
            "content" => [
              { "type" => "tool_use", "name" => "Bash", "id" => "u1", "input" => { "command" => "bin/rspec spec/models/widget_spec.rb &" } }
            ]
          }
        }.to_json,
        {
          "type" => "assistant",
          "message" => {
            "content" => [
              { "type" => "text", "text" => "Done." }
            ]
          }
        }.to_json
      ].join("\n")
    )
    allow(handler).to receive(:diff_against_default).and_return("diff --git a/app.rb b/app.rb\n+existing")
    allow(handler).to receive(:diff_against_sha).and_return("")

    expect(AgenticWaitingNoDiffDetector.detect?(run)).to be(true)

    expect { handler.call }.not_to raise_error

    expect(run.job_logs.pluck(:chunk).join("\n")).to include(
      "no changes were needed -- report_main_concern was filed for this repair lineage"
    )
  end

  it "publishes merge-train repair commits on the integration branch for later base-moved recovery" do
    epic = Factories.epic(user: user, repository: repository)
    member = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      issue_number: 100,
      pr_number: 600,
      branch_name: "syrus/issue-100",
      state: "landing"
    )
    train = MergeTrain.create!(
      epic: epic,
      repository: repository,
      base_branch: "master",
      integration_branch: "syrus/merge-train-epic-#{epic.id}-repair",
      integration_sha: "pre_fix_sha"
    )
    MergeTrainMember.create!(merge_train: train, job: member, position: 0)
    merge_train_workflow = Workflow.create!(
      job: member,
      trigger_kind: "merge_train",
      agent_provider: member.agent_provider,
      chain_template: [],
      artifacts: { "merge_train_id" => train.id }
    )
    merge_train_step = Step.create!(
      workflow: merge_train_workflow,
      kind: "landing_fix",
      position: 3,
      iteration: 2,
      loop_id: SecureRandom.uuid
    )
    merge_train_run = merge_train_step.runs.create!(
      job: member,
      trigger_kind: "merge_train",
      agent_provider: merge_train_workflow.agent_provider,
      iteration: merge_train_step.iteration
    )
    merge_train_handler = described_class.new(merge_train_run)
    fake_ws = instance_double(WorkflowWorkspace, setup: nil, path: @ws_path)
    git = instance_double(GitRunner)

    allow(merge_train_handler).to receive(:workspace).and_return(fake_ws)
    allow(merge_train_handler).to receive(:run_agent)
    allow(merge_train_handler).to receive(:commit_agent_changes)
    allow(merge_train_handler).to receive(:assert_branch_history_intact!)
    allow(merge_train_handler).to receive(:diff_against_default).and_return("diff --git a/app.rb b/app.rb\n+ok")
    allow(merge_train_handler).to receive(:diff_against_sha).and_return("diff --git a/app.rb b/app.rb\n+ok")
    allow(merge_train_handler).to receive(:head_sha).and_return("landing_fix_sha")
    allow(merge_train_handler).to receive(:recent_branch_commits).and_return([])
    allow(merge_train_handler).to receive(:streaming_git).and_return(git)
    allow(GithubAuthenticatedGit).to receive(:run).and_yield("https://push.example/repo.git")
    allow(git).to receive(:run)
    allow(git).to receive(:run).with("rev-parse", "HEAD", chdir: @ws_path.to_s).and_return("landing_fix_sha\n")
    allow(git).to receive(:run)
      .with("rev-parse", "--verify", "refs/heads/#{train.integration_branch}", chdir: @ws_path.to_s)
      .and_return("pre_fix_sha\n")
    allow(git).to receive(:run)
      .with("rev-parse", "--abbrev-ref", "HEAD", chdir: @ws_path.to_s)
      .and_return("#{train.integration_branch}\n")
    allow(git).to receive(:run)
      .with("ls-remote", "--heads", "https://push.example/repo.git", "refs/heads/#{train.integration_branch}", chdir: @ws_path.to_s)
      .and_return("pre_fix_sha\trefs/heads/#{train.integration_branch}\n")

    stub_issue(member)
    merge_train_handler.call

    expect(git).to have_received(:run)
      .with("checkout", "-B", train.integration_branch, "landing_fix_sha", chdir: @ws_path.to_s)
    expect(git).to have_received(:run).with(
      "push",
      "--force-with-lease=refs/heads/#{train.integration_branch}:pre_fix_sha",
      "https://push.example/repo.git",
      "HEAD:refs/heads/#{train.integration_branch}",
      chdir: @ws_path.to_s
    )
    expect(git).to have_received(:run)
      .with("update-ref", "refs/remotes/origin/#{train.integration_branch}", "landing_fix_sha", chdir: @ws_path.to_s)
    expect(train.reload.integration_sha).to eq("landing_fix_sha")
    expect(merge_train_workflow.reload.artifact(WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT)).to eq(train.integration_branch)
  end

  # Landing lanes grade in parallel and serialize only the merge, so another
  # unit can land while a train is repairing a failed grade. A train used to
  # regrade its whole stale tree after the repair -- a full pass of grader
  # capacity -- only for the land step to find the moved base, rebase, and
  # grade everything again.
  describe "a merge train whose base moved while it was repairing" do
    let_it_be(:epic) { Factories.epic(user: user, repository: repository) }
    let_it_be(:member) do
      Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 100,
                           pr_number: 600, branch_name: "syrus/issue-100", state: "landing")
    end
    let_it_be(:train) do
      MergeTrain.create!(epic: epic, repository: repository, base_branch: "master",
                         integration_branch: "syrus/merge-train-epic-#{epic.id}-moved", integration_sha: "integration_sha")
        .tap { |created| MergeTrainMember.create!(merge_train: created, job: member, position: 0) }
    end
    let(:train_workflow) do
      Workflows::MergeTrain.instantiate(
        job: member,
        artifacts: { "merge_train_id" => train.id, Steps::MergeTrainLand::BASE_SHA_ARTIFACT => "built_base_sha" }
      )
    end
    let(:git) { instance_double(GitRunner) }

    def fail_first_grade!
      collect = train_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      train_workflow.steps.where("position < ?", collect.position).update_all(state: "succeeded")
      train_workflow.steps.where("position >= ?", collect.position).update_all([ "position = position + ?", 1 ])
      grader = Step.create!(workflow: train_workflow, kind: "grader", position: collect.position, iteration: 1,
                            loop_id: collect.loop_id, state: "failed",
                            details: { "name" => "rspec", "required" => true, "command" => "bin/rspec", "exit_code" => 1 })
      grader_run = grader.runs.create!(job: member, trigger_kind: "merge_train", state: "failed", iteration: 1)
      allow(TestEvidenceLookup).to receive(:failed_test_cases_for).with(grader_run, "rspec")
        .and_return([ { "suite_name" => "spec/a_spec.rb", "name" => "spec/a_spec.rb", "file_path" => "spec/a_spec.rb", "identity" => "spec/a_spec.rb" } ])
      StepDispatcher.fail_from(collect.reload)
      train_workflow.steps.find_by!(kind: "landing_fix", iteration: 2)
    end

    def repair_handler(repair_step, current_base:)
      stub_issue(member)
      repair_run = repair_step.runs.order(:created_at).last ||
        repair_step.runs.create!(job: member, trigger_kind: "merge_train", agent_provider: train_workflow.agent_provider, iteration: repair_step.iteration)
      described_class.new(repair_run).tap do |repair|
        allow(repair).to receive(:workspace).and_return(instance_double(WorkflowWorkspace, setup: nil, path: @ws_path))
        allow(repair).to receive(:run_agent)
        allow(repair).to receive(:commit_agent_changes)
        allow(repair).to receive(:assert_branch_history_intact!)
        allow(repair).to receive(:diff_against_default).and_return("diff --git a/app.rb b/app.rb\n+existing")
        allow(repair).to receive(:diff_against_sha).and_return("")
        allow(repair).to receive(:head_sha).and_return("integration_sha")
        allow(repair).to receive(:recent_branch_commits).and_return([])
        allow(repair).to receive(:streaming_git).and_return(git)
        allow(GithubAuthenticatedGit).to receive(:run).and_yield("https://push.example/repo.git")
        allow(git).to receive(:run)
        if current_base.is_a?(Exception)
          allow(git).to receive(:run).with("fetch", "https://push.example/repo.git", "refs/heads/master", chdir: @ws_path.to_s).and_raise(current_base)
        else
          allow(git).to receive(:run).with("rev-parse", "FETCH_HEAD", chdir: @ws_path.to_s).and_return("#{current_base}\n")
        end
      end
    end

    def regrade_steps
      train_workflow.steps.where(kind: %w[ grader_fanout grader_collect ], iteration: 2)
    end

    it "skips regrading the stale tree and hands the train to the land step's base-moved recovery" do
      repair_step = fail_first_grade!
      repair_handler(repair_step, current_base: "moved_base_sha").call
      repair_step.reload.succeed!

      expect(regrade_steps.pluck(:state).uniq).to eq([ "skipped" ])
      expect(train_workflow.steps.where(kind: "grader_collect")).to all(be_retry_until_barrier_superseded)
      expect(repair_step.runs.last.job_logs.pluck(:chunk).join("\n"))
        .to include("master moved from built_bas to moved_bas while the train was repairing")

      land = train_workflow.steps.find_by!(kind: "merge_train_land")
      expect { StepDispatcher.advance_from(repair_step) }.to change { land.reload.runs.count }.by(1)
    end

    it "regrades as usual when the base has not moved" do
      repair_step = fail_first_grade!
      repair_handler(repair_step, current_base: "built_base_sha").call

      expect(regrade_steps.pluck(:state).uniq).to eq([ "queued" ])
      expect(train_workflow.steps.where(kind: "grader_collect").none?(&:retry_until_barrier_superseded?)).to be(true)
    end

    it "regrades as usual when the base cannot be read" do
      repair_step = fail_first_grade!
      repair_handler(repair_step, current_base: GitRunner::GitError.new(%w[git fetch], 128, "fatal: unable to access")).call

      expect(regrade_steps.pluck(:state).uniq).to eq([ "queued" ])
      expect(repair_step.runs.last.job_logs.pluck(:chunk).join("\n")).to include("could not read master to check for a moved base")
    end
  end

  def landing_fix_step
    workflow.steps.find_by(kind: "landing_fix") || begin
      grader_collect = workflow.steps.find_by!(kind: "grader_collect")
      Step.create!(
        workflow: workflow,
        kind: "landing_fix",
        position: grader_collect.position + 1,
        iteration: 2,
        loop_id: grader_collect.loop_id
      )
    end
  end
end
