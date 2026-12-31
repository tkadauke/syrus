require "rails_helper"

RSpec.describe WorkUnits::Gates::CiRepairSafety do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let(:base_sha) { "abc1234567890000000000000000000000000000" }
  let(:head_sha) { "def1234567890000000000000000000000000000" }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "approved", commits_behind_base: 0) }

  def ci_unit_for(target_job, artifacts: { "head_sha" => head_sha, "base_sha" => base_sha }, state: "queued")
    workflow = Workflow.create!(job: target_job, trigger_kind: "ci_failure", state: state, artifacts: artifacts)
    intent = WorkIntent.create!(
      kind: "ci_failure",
      state: "requested",
      repository: target_job.repository,
      scope_type: "job",
      scope_id: target_job.id,
      actor: target_job.user,
      source_type: "spec",
      payload_artifacts: artifacts
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "ci_failure",
      state: state,
      repository: target_job.repository,
      scope_type: "job",
      scope_id: target_job.id,
      workflow: workflow
    )
    unit.work_unit_members.create!(job: target_job, role: "primary")
    unit
  end

  def step_for(workflow, kind:, position:)
    Step.create!(workflow: workflow, kind: kind, position: position)
  end

  def add_ci_retry_template!(workflow)
    workflow.update!(
      chain_template: [
        { "type" => "step", "kind" => "prepare" },
        {
          "type" => "retry_until",
          "max_iterations" => 3,
          "repair" => [ "analyze_and_fix" ],
          "check" => [ "grader_fanout", "grader_collect" ],
          "repair_first" => true
        },
        { "type" => "step", "kind" => "summarize_amend" }
      ]
    )
  end

  before do
    repository.update!(
      last_health_checked_sha: base_sha,
      last_ci_evaluated_sha: base_sha,
      last_graded_sha: base_sha,
      ci_health: "healthy",
      grader_health: "healthy"
    )
  end

  it "passes CI repair when the base is known healthy and no duplicate repair is active" do
    unit = ci_unit_for(job)

    result = described_class.call(unit)

    expect(result).to be_pass
  end

  it "blocks queued CI repair when repository CI repair is disabled" do
    repository.update!(ci_repair_enabled: false)

    result = described_class.call(ci_unit_for(job))

    expect(result).to be_blocked
    expect(result.reason).to eq("ci_repair_disabled")
    expect(result.details).to include("kind" => "ci_repair_disabled")
  end

  it "allows an operator-initiated CI repair when repository CI repair is disabled" do
    repository.update!(ci_repair_enabled: false)
    unit = ci_unit_for(job, artifacts: {
      "head_sha" => head_sha,
      "base_sha" => base_sha,
      "manual_ci_repair" => { "source" => "manual_poll" }
    })

    expect(described_class.call(unit)).to be_pass
  end

  it "still applies existing safety checks to an operator-initiated CI repair" do
    repository.update!(ci_repair_enabled: false)
    job.update!(commits_behind_base: 3)
    unit = ci_unit_for(job, artifacts: {
      "head_sha" => head_sha,
      "base_sha" => base_sha,
      "manual_ci_repair" => { "source" => "manual_poll" }
    })

    result = described_class.call(unit)

    expect(result).to be_blocked
    expect(result.reason).to eq("ci_repair_safety")
    expect(result.details).to include(
      "kind" => "branch_behind_base",
      "commits_behind_base" => 3
    )
  end

  it "lets an admitted CI repair continue when the repository setting is disabled" do
    repository.update!(ci_repair_enabled: false)
    unit = ci_unit_for(job, state: "running")
    first_step = step_for(unit.workflow, kind: "prepare", position: 0)
    later_step = step_for(unit.workflow, kind: "summarize_amend", position: 1)

    expect(described_class.call(unit, step: first_step)).to be_blocked
    expect(described_class.call(unit, step: later_step)).to be_pass
  end

  it "blocks CI repair when the branch is known behind its base" do
    job.update!(commits_behind_base: 3)
    unit = ci_unit_for(job)

    result = described_class.call(unit)

    expect(result).to be_blocked
    expect(result.reason).to eq("ci_repair_safety")
    expect(result.details).to include(
      "kind" => "branch_behind_base",
      "commits_behind_base" => 3
    )
  end

  it "blocks CI repair until the base SHA has healthy main-branch evidence" do
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older")
    unit = ci_unit_for(job)

    result = described_class.call(unit)

    expect(result).to be_blocked
    expect(result.details).to include("kind" => "base_not_known_healthy", "base_sha" => base_sha)
  end

  it "consults the Job's development branch rather than healthy release-branch evidence" do
    repository.update!(main_branch_health_enabled: true)
    job.update!(target_branch: "develop")
    MainBranchHealth::HealthCheck.create!(
      repository: repository, branch: "main", sha: base_sha, checked_at: Time.current, source: "ci_poll",
      ci_health: "healthy", grader_health: "healthy"
    )
    MainBranchHealth::HealthCheck.create!(
      repository: repository, branch: "develop", sha: base_sha, checked_at: Time.current, source: "ci_poll",
      ci_health: "broken", grader_health: "broken"
    )

    result = described_class.call(ci_unit_for(job))

    expect(result).to be_blocked
    expect(result.details).to include("kind" => "base_not_known_healthy")
  end

  it "passes when an unknown-health base does not have one of the Job's failing checks" do
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older")
    job.update!(pr_checks_failing_names: [ "rspec", "react" ])
    MainBranchHealth::HealthCheck.create!(
      repository: repository, sha: base_sha, checked_at: Time.current, source: "ci_poll",
      ci_health: "broken", grader_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
    )

    expect(described_class.call(ci_unit_for(job))).to be_pass
  end

  it "blocks when every Job failure is also failing on the unknown-health base" do
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older")
    job.update!(pr_checks_failing_names: [ "rspec" ])
    MainBranchHealth::HealthCheck.create!(
      repository: repository, sha: base_sha, checked_at: Time.current, source: "ci_poll",
      ci_health: "broken", grader_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
    )

    result = described_class.call(ci_unit_for(job))

    expect(result).to be_blocked
    expect(result.details).to include("kind" => "base_not_known_healthy")
  end

  it "blocks when neither base health nor failing check names are recorded" do
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older")
    job.update!(pr_checks_failing_names: nil)

    result = described_class.call(ci_unit_for(job))

    expect(result).to be_blocked
    expect(result.details).to include("kind" => "base_not_known_healthy")
  end

  it "passes a stacked Job with a failure absent from its unevaluated parent base" do
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older")
    parent = Factories.job_record(
      user: user, repository: repository, issue_number: 41, state: "implemented",
      pr_checks_failing_names: [ "rspec" ]
    )
    job.update!(parent_job: parent, pr_checks_failing_names: [ "rspec", "react" ])

    expect(described_class.call(ci_unit_for(job))).to be_pass
  end

  it "does not exempt a stacked failure already recorded on its parent" do
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older")
    parent = Factories.job_record(
      user: user, repository: repository, issue_number: 41, state: "implemented",
      pr_checks_failing_names: [ "rspec" ]
    )
    job.update!(parent_job: parent, pr_checks_failing_names: [ "rspec" ])

    result = described_class.call(ci_unit_for(job))

    expect(result).to be_blocked
    expect(result.details).to include("kind" => "base_not_known_healthy")
  end

  it "marks an unknown-health base as superseded when it is no longer the job's current base" do
    current_base_sha = "9991234567890000000000000000000000000000"
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older")
    job.update!(pr_checks_base_sha: current_base_sha)
    unit = ci_unit_for(job)

    result = described_class.call(unit)

    expect(result).to be_blocked
    expect(result.details).to include(
      "kind" => "base_not_known_healthy",
      "base_sha" => base_sha,
      "current_base_sha" => current_base_sha,
      "base_superseded" => true
    )
  end

  describe ".superseded_base?" do
    before { repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older") }

    # Main health only grades the branch head. A base that was never graded
    # while it was the head will never be graded once main moves on, so a
    # repair waiting for it would wait forever even though the Job still
    # records it as its base.
    it "counts a base main health moved past after the repair began waiting" do
      job.update!(pr_checks_base_sha: base_sha)
      waiting_since = 2.days.ago
      MainBranchHealth::HealthCheck.create!(
        repository: repository, branch: "main", sha: "fff1234567890000000000000000000000000000",
        checked_at: 1.day.ago, source: "ci_poll", ci_health: "healthy", grader_health: "healthy"
      )

      expect(described_class.superseded_base?(job, base_sha, since: waiting_since)).to be(true)
      expect(described_class.superseded_base?(job, base_sha)).to be(false)
    end

    # Regression (formal/SyrusModel/BaseSupersession.lean): only an observation
    # of the branch head says main moved past the base. A main grade of an
    # older commit that finishes after the repair began waiting, or a grade
    # recorded without a SHA, says nothing about the base being stale.
    {
      "a late grade of an older commit" => "0ld1234567890000000000000000000000000000",
      "a grade recorded without a SHA" => "unknown"
    }.each do |description, sha|
      it "does not count #{description} as main moving past the base" do
        job.update!(pr_checks_base_sha: base_sha)
        repository.update!(last_health_checked_sha: base_sha)
        MainBranchHealth::HealthCheck.create!(
          repository: repository, branch: "main", sha: sha,
          checked_at: 1.day.ago, source: "grader_workflow", ci_health: "healthy", grader_health: "healthy"
        )

        expect(described_class.superseded_base?(job, base_sha, since: 2.days.ago)).to be(false)
      end
    end

    it "counts a grade of the head main health is tracking, for repositories without CI" do
      job.update!(pr_checks_base_sha: base_sha)
      head = "fff1234567890000000000000000000000000000"
      repository.update!(last_health_checked_sha: head)
      MainBranchHealth::HealthCheck.create!(
        repository: repository, branch: "main", sha: head,
        checked_at: 1.day.ago, source: "grader_workflow", ci_health: "not_configured", grader_health: "healthy"
      )

      expect(described_class.superseded_base?(job, base_sha, since: 2.days.ago)).to be(true)
    end

    it "does not count a base while main health has checked nothing newer" do
      job.update!(pr_checks_base_sha: base_sha)
      MainBranchHealth::HealthCheck.create!(
        repository: repository, branch: "main", sha: "fff1234567890000000000000000000000000000",
        checked_at: 3.days.ago, source: "ci_poll", ci_health: "healthy", grader_health: "healthy"
      )
      MainBranchHealth::HealthCheck.create!(
        repository: repository, branch: "main", sha: base_sha,
        checked_at: 1.day.ago, source: "ci_poll", ci_health: "broken", grader_health: "broken"
      )

      expect(described_class.superseded_base?(job, base_sha, since: 2.days.ago)).to be(false)
    end
  end

  it "re-applies base health safety to later CI retry loop phases" do
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older")
    unit = ci_unit_for(job, state: "running")
    workflow = unit.workflow
    add_ci_retry_template!(workflow)
    step_for(workflow, kind: "prepare", position: 0)
    analyze = step_for(workflow, kind: "analyze_and_fix", position: 1).tap { |step| step.update!(loop_id: "loop-1") }
    grader = step_for(workflow, kind: "grader", position: 2).tap { |step| step.update!(loop_id: "loop-1") }
    summarize = step_for(workflow, kind: "summarize_amend", position: 3)

    launch_result = described_class.call(unit, step: workflow.first_step)
    analyze_result = described_class.call(unit, step: analyze)
    grader_result = described_class.call(unit, step: grader)
    summarize_result = described_class.call(unit, step: summarize)

    expect(launch_result).to be_blocked
    expect(launch_result.details).to include("kind" => "base_not_known_healthy")
    expect(analyze_result).to be_blocked
    expect(analyze_result.details).to include("kind" => "base_not_known_healthy")
    expect(grader_result).to be_blocked
    expect(grader_result.details).to include("kind" => "base_not_known_healthy")
    expect(summarize_result).to be_pass
  end

  it "reports an active main-branch repair for the same base before retrying CI repair" do
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older")
    unit = ci_unit_for(job, state: "running")
    workflow = unit.workflow
    add_ci_retry_template!(workflow)
    step_for(workflow, kind: "prepare", position: 0)
    analyze = step_for(workflow, kind: "analyze_and_fix", position: 1).tap { |step| step.update!(loop_id: "loop-1") }
    repair_job = Job.create!(
      user: user,
      repository: repository,
      kind: "direct",
      system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
      issue_title: Job::MAIN_BRANCH_REPAIR_TITLE,
      issue_body: "Main branch health is broken.\nCommit: #{base_sha}\n",
      issue_number: nil
    )
    repair_workflow = Workflow.create!(job: repair_job, trigger_kind: "main_branch_repair", state: "running")

    result = described_class.call(unit, step: analyze)

    expect(result).to be_blocked
    expect(result.details).to include(
      "kind" => "base_repair_active",
      "base_sha" => base_sha,
      "repair_workflow_id" => repair_workflow.id,
      "repair_job_id" => repair_job.id,
      "repair_trigger_kind" => "main_branch_repair"
    )
  end

  it "does not require healthy base evidence when main-branch health checking is disabled" do
    repository.update!(main_branch_health_enabled: false, last_health_checked_sha: "older")
    unit = ci_unit_for(job)

    result = described_class.call(unit)

    expect(result).to be_pass
  end

  it "blocks duplicate CI repairs for the same repository base SHA" do
    other = Factories.job_record(user: user, repository: repository, issue_number: 43, state: "approved", commits_behind_base: 0)
    duplicate = ci_unit_for(other, state: "running")
    unit = ci_unit_for(job)

    result = described_class.call(unit)

    expect(result).to be_blocked
    expect(result.details).to include(
      "kind" => "duplicate_active_ci_repair",
      "duplicate_workflow_id" => duplicate.workflow_id,
      "duplicate_job_id" => other.id
    )
  end

  it "still blocks a duplicate when an introduced failure exempts unknown base health" do
    repository.update!(main_branch_health_enabled: true, last_health_checked_sha: "older")
    job.update!(pr_checks_failing_names: [ "rspec", "react" ])
    MainBranchHealth::HealthCheck.create!(
      repository: repository, sha: base_sha, checked_at: Time.current, source: "ci_poll",
      ci_health: "broken", grader_health: "broken", ci_failed_checks: [ { "name" => "rspec" } ]
    )
    other = Factories.job_record(user: user, repository: repository, issue_number: 43, state: "approved", commits_behind_base: 0)
    duplicate = ci_unit_for(other, state: "running")
    unit = ci_unit_for(job)

    result = described_class.call(unit)

    expect(result).to be_blocked
    expect(result.details).to include(
      "kind" => "duplicate_active_ci_repair",
      "duplicate_workflow_id" => duplicate.workflow_id,
      "duplicate_job_id" => other.id
    )
  end

  it "lets only the oldest of two queued CI repairs reserve the same base" do
    older_job = Factories.job_record(user: user, repository: repository, issue_number: 45, state: "approved", commits_behind_base: 0)
    older = ci_unit_for(older_job)
    newer = ci_unit_for(job)

    expect(described_class.call(older)).to be_pass

    result = described_class.call(newer)
    expect(result).to be_blocked
    expect(result.details).to include(
      "kind" => "duplicate_active_ci_repair",
      "duplicate_workflow_id" => older.workflow_id
    )
  end

  it "does not let a blocked CI repair reserve its base" do
    other = Factories.job_record(user: user, repository: repository, issue_number: 46, state: "approved", commits_behind_base: 0)
    ci_unit_for(other, state: "blocked")
    unit = ci_unit_for(job)

    expect(described_class.call(unit)).to be_pass
  end

  it "ignores unowned queued CI repair workflows when checking for duplicates" do
    other = Factories.job_record(user: user, repository: repository, issue_number: 44, state: "approved", commits_behind_base: 0)
    Workflow.create!(
      job: other,
      trigger_kind: "ci_failure",
      state: "queued",
      artifacts: { "head_sha" => "other-head", "base_sha" => base_sha }
    )
    unit = ci_unit_for(job)

    result = described_class.call(unit)

    expect(result).to be_pass
  end
end
