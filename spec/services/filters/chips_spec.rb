require "rails_helper"

# Per-chip smoke tests. The Compiler is exercised via the public
# Filters::Compiler.call entry — these specs lean on it rather than
# instantiating chip classes directly so the AST round-trip is part
# of the coverage.
RSpec.describe "Filters::Chips" do
  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  def run(field:, op:, value:, scope: Job.where(user: user))
    # Scope to the test's user so leakage from prior specs in the same
    # suite (or before(:context) seeds for unrelated users) doesn't
    # pollute results. The Repository chip still sees multiple repos
    # within the user's scope.
    run_tree({ "field" => field, "op" => op, "value" => value }, scope: scope)
  end

  def run_tree(tree, scope: Job.where(user: user))
    Filters::Compiler.call(Filters::Ast.parse(tree), scope: scope, user: user)
  end

  def run_inbox_with_eligibility(scope: Job.where(user: user))
    run_tree(
      {
        "and" => [
          { "field" => "attention", "op" => "is", "value" => "inbox" },
          { "field" => "eligible_approver", "op" => "is", "value" => "me" }
        ]
      },
      scope: scope
    )
  end

  def create_blocked_work_unit_for(job, kind: "initial", blocked_reason: "admission_control")
    workflow = Workflow.create!(job: job, trigger_kind: kind, state: "running")
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: kind,
      state: "blocked",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow,
      blocked_reason: blocked_reason
    )
    unit.work_unit_members.create!(job: job, role: "primary")
    unit
  end

  # bypass_dedup: true simulates a legacy WorkUnit row that predates the
  # active_dedup_key uniqueness guarantee , for specs that
  # deliberately construct multiple active units for one (job, kind) to
  # exercise "pick the latest" filter/query logic. The app's own launch
  # path can no longer produce that state.
  def create_running_work_unit_for(primary_job, member_jobs: [ primary_job ], kind: "initial", bypass_dedup: false)
    workflow = Workflow.create!(job: primary_job, trigger_kind: kind, state: "running")
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: primary_job.repository,
      scope_type: "job",
      scope_id: primary_job.id
    )
    unit = WorkUnit.new(
      work_intent: intent,
      kind: kind,
      state: "running",
      repository: primary_job.repository,
      scope_type: "job",
      scope_id: primary_job.id,
      workflow: workflow
    )
    bypass_dedup ? unit.save!(validate: false) : unit.save!
    member_jobs.each_with_index do |job, index|
      unit.work_unit_members.create!(job: job, role: index.zero? ? "primary" : "member")
    end
    unit
  end

  def create_queued_work_unit_for(primary_job, member_jobs: [ primary_job ], kind: "initial", bypass_dedup: false)
    workflow = Workflow.create!(job: primary_job, trigger_kind: kind, state: "queued")
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: primary_job.repository,
      scope_type: "job",
      scope_id: primary_job.id
    )
    unit = WorkUnit.new(
      work_intent: intent,
      kind: kind,
      state: "queued",
      repository: primary_job.repository,
      scope_type: "job",
      scope_id: primary_job.id,
      workflow: workflow
    )
    bypass_dedup ? unit.save!(validate: false) : unit.save!
    member_jobs.each_with_index do |job, index|
      unit.work_unit_members.create!(job: job, role: index.zero? ? "primary" : "member")
    end
    unit
  end

  def set_feature(slug, enabled)
    Feature.find_or_create_by!(slug: slug) do |feature|
      feature.category = "Operations"
      feature.name = slug.humanize
    end.update!(enabled: enabled)
    Feature.clear_enabled_cache!(slug)
  end

  describe "state" do
    it "filters by exact state" do
      queued_job = Factories.job_with_run(repository: repo, issue_number: 1)
      closed_job = Factories.job_with_run(repository: repo, issue_number: 2)
      closed_job.close!; closed_job.save!

      expect(run(field: "state", op: "is", value: queued_job.state)).to contain_exactly(queued_job)
    end

    it "supports is_one_of for multi-value matches" do
      queued_job = Factories.job_with_run(repository: repo, issue_number: 1)
      closed_job = Factories.job_with_run(repository: repo, issue_number: 2)
      closed_job.close!; closed_job.save!

      expect(run(field: "state", op: "is_one_of", value: [ queued_job.state, "closed" ])).to contain_exactly(queued_job, closed_job)
    end
  end

  describe "closure_reason" do
    it "keeps NULL rows when filtering by a negative enum operator" do
      open = Factories.job_record(repository: repo, issue_number: 1, state: "queued", closure_reason: nil)
      cancelled = Factories.job_record(repository: repo, issue_number: 2, state: "closed", closure_reason: "cancelled")
      Factories.job_record(repository: repo, issue_number: 3, state: "closed", closure_reason: "pr_merged")

      expect(run(field: "closure_reason", op: "is_not", value: "pr_merged")).to contain_exactly(open, cancelled)
      expect(run(field: "closure_reason", op: "is_none_of", value: [ "pr_merged" ])).to contain_exactly(open, cancelled)
    end
  end

  describe "repository_id" do
    it "filters to one repository" do
      api = Factories.repository(user: user, owner: "acme", name: "api")
      mine = Factories.job_with_run(repository: repo, issue_number: 1)
      Factories.job_with_run(repository: api, issue_number: 2)

      expect(run(field: "repository_id", op: "is", value: repo.id)).to contain_exactly(mine)
    end
  end

  describe "epic_id" do
    it "keeps NULL rows when filtering by a negative FK operator" do
      epic = Factories.epic(user: user, repository: repo)
      epicless = Factories.job_record(repository: repo, issue_number: 1, epic_id: nil)
      other_epic = Factories.epic(user: user, repository: repo)
      different = Factories.job_record(repository: repo, issue_number: 2, epic: other_epic)
      Factories.job_record(repository: repo, issue_number: 3, epic: epic)

      expect(run(field: "epic_id", op: "is_not", value: epic.id)).to contain_exactly(epicless, different)
      expect(run(field: "epic_id", op: "is_none_of", value: [ epic.id ])).to contain_exactly(epicless, different)
    end
  end

  describe "branch_name" do
    it "keeps NULL rows when filtering by a negative string operator" do
      without_branch = Factories.job_record(repository: repo, issue_number: 1, branch_name: nil)
      other_branch = Factories.job_record(repository: repo, issue_number: 2, branch_name: "syrus/bar")
      Factories.job_record(repository: repo, issue_number: 3, branch_name: "syrus/foo")

      expect(run(field: "branch_name", op: "does_not_contain", value: "foo")).to contain_exactly(without_branch, other_branch)
      expect(run(field: "branch_name", op: "not_equals", value: "syrus/foo")).to contain_exactly(without_branch, other_branch)
    end
  end

  describe "pr_present" do
    it "matches jobs with a PR when op is is_true" do
      with_pr = Factories.job_with_run(repository: repo, issue_number: 1, pr_number: 42)
      Factories.job_with_run(repository: repo, issue_number: 2)

      expect(run(field: "pr_present", op: "is_true", value: nil)).to contain_exactly(with_pr)
    end

    it "matches jobs without a PR when op is is_false" do
      Factories.job_with_run(repository: repo, issue_number: 1, pr_number: 42)
      without = Factories.job_with_run(repository: repo, issue_number: 2)

      expect(run(field: "pr_present", op: "is_false", value: nil)).to contain_exactly(without)
    end
  end

  describe "investigation" do
    it "matches investigation jobs when op is is_true" do
      investigation_job = Factories.job_record(repository: repo, issue_number: nil, kind: "direct", investigation: true)
      Factories.job_record(repository: repo, issue_number: 1, kind: "issue")

      expect(run(field: "investigation", op: "is_true", value: nil)).to contain_exactly(investigation_job)
    end

    it "excludes investigation jobs when op is is_false" do
      Factories.job_record(repository: repo, issue_number: nil, kind: "direct", investigation: true)
      ordinary = Factories.job_record(repository: repo, issue_number: 1, kind: "issue")

      expect(run(field: "investigation", op: "is_false", value: nil)).to contain_exactly(ordinary)
    end
  end

  describe "age" do
    it "filters by created_at within the named window" do
      fresh = Factories.job_with_run(repository: repo, issue_number: 1)
      old = Factories.job_with_run(repository: repo, issue_number: 2)
      old.update!(created_at: 30.days.ago)

      expect(run(field: "age", op: "is", value: "1d")).to contain_exactly(fresh)
    end
  end

  describe "has_active_run" do
    it "matches only jobs with active Runs, not pending WorkUnit ownership" do
      owner = Factories.job_record(repository: repo, issue_number: 10, state: "running")
      member = Factories.job_record(repository: repo, issue_number: 11, state: "running")
      inactive = Factories.job_record(repository: repo, issue_number: 12, state: "implemented")
      workflow = WorkUnits::Launcher.instantiate(kind: "merge_train", job: owner)
      workflow.update!(state: "running")
      workflow.work_unit.work_unit_members.create!(job: member, role: "member")

      expect(run(field: "has_active_run", op: "is_true", value: nil)).to be_empty
      expect(run(field: "has_active_run", op: "is_false", value: nil)).to include(owner, member, inactive)

      step = workflow.steps.create!(kind: "merge_train_assemble", position: 1, state: "running")
      Run.create!(job: owner, step: step, state: "running", trigger_kind: workflow.trigger_kind, agent_provider: owner.agent_provider)

      expect(run(field: "has_active_run", op: "is_true", value: nil)).to contain_exactly(owner)
    end
  end

  describe "tags" do
    let(:bug) { Factories.tag(user: user, name: "bug") }
    let(:epic) { Factories.tag(user: user, name: "epic") }

    it "contains_any returns jobs with at least one of the tags" do
      tagged = Factories.job_with_run(repository: repo, issue_number: 1)
      tagged.tags << bug
      Factories.job_with_run(repository: repo, issue_number: 2)

      expect(run(field: "tags", op: "contains_any", value: [ bug.id ])).to contain_exactly(tagged)
    end

    it "contains_all only matches jobs with every listed tag" do
      both = Factories.job_with_run(repository: repo, issue_number: 1)
      both.tags << bug
      both.tags << epic
      one = Factories.job_with_run(repository: repo, issue_number: 2)
      one.tags << bug

      expect(run(field: "tags", op: "contains_all", value: [ bug.id, epic.id ])).to contain_exactly(both)
    end

    it "contains_none excludes jobs that have any of the listed tags" do
      tagged = Factories.job_with_run(repository: repo, issue_number: 1)
      tagged.tags << bug
      untagged = Factories.job_with_run(repository: repo, issue_number: 2)

      expect(run(field: "tags", op: "contains_none", value: [ bug.id ])).to contain_exactly(untagged)
    end
  end

  describe "attention preset" do
    it "pinned: returns only jobs pinned by the operator" do
      pinned = Factories.job_with_run(repository: repo, issue_number: 1)
      Factories.job_with_run(repository: repo, issue_number: 2)
      Factories.job_pin(user: user, job: pinned)

      expect(run(field: "attention", op: "is", value: "pinned")).to contain_exactly(pinned)
    end

    it "in_progress: includes WorkUnit-owned running work but excludes queued and paused work" do
      running = Factories.job_record(repository: repo, issue_number: 1, state: "running")
      landing_running = Factories.job_record(repository: repo, issue_number: 2, state: "landing")
      queued_rebase = Factories.job_record(repository: repo, issue_number: 3, state: "approved")
      running_rebase = Factories.job_record(repository: repo, issue_number: 4, state: "approved")
      finished_rebase = Factories.job_record(repository: repo, issue_number: 5, state: "approved")
      landing_queued = Factories.job_record(repository: repo, issue_number: 6, state: "landing")
      running_merge_train = Factories.job_record(repository: repo, issue_number: 8, state: "approved")
      running_retry = Factories.job_record(repository: repo, issue_number: 9, state: "failed")
      running_ci_failure = Factories.job_record(repository: repo, issue_number: 10, state: "implemented")
      old_running_workflow = Factories.job_record(repository: repo, issue_number: 11, state: "approved")
      paused_running = Factories.job_record(repository: repo, issue_number: 12, state: "approved")
      manually_paused_running = Factories.job_record(repository: repo, issue_number: 13, state: "running", manual_paused: true, manual_paused_at: Time.current, manual_paused_by_user: user)
      blocked_work_unit = Factories.job_record(repository: repo, issue_number: 14, state: "running")
      work_unit_owner = Factories.job_record(repository: repo, issue_number: 15, state: "running")
      work_unit_member = Factories.job_record(repository: repo, issue_number: 16, state: "approved")
      work_unit_repairing = Factories.job_record(repository: repo, issue_number: 17, state: "failed")
      queued_repairing = Factories.job_record(repository: repo, issue_number: 18, state: "approved")
      Factories.job_record(repository: repo, issue_number: 7, state: "approved")

      create_queued_work_unit_for(queued_rebase, kind: "rebase")
      create_running_work_unit_for(running_rebase, kind: "rebase")
      Workflow.create!(job: finished_rebase, trigger_kind: "rebase", state: "succeeded")
      create_running_work_unit_for(landing_running, kind: "auto_merge")
      create_queued_work_unit_for(landing_queued, kind: "auto_merge")
      create_running_work_unit_for(running_merge_train, kind: "merge_train")
      create_running_work_unit_for(running_retry, kind: "retry")
      create_running_work_unit_for(running_ci_failure, kind: "ci_failure")
      Workflow.create!(job: old_running_workflow, trigger_kind: "rebase", state: "running")
      Workflow.create!(job: old_running_workflow, trigger_kind: "retry", state: "succeeded")
      Workflow.create!(
        job: paused_running,
        trigger_kind: "initial",
        state: "running",
        artifacts: { "pause_reason" => "workflow_admission_budget" }
      )
      create_blocked_work_unit_for(blocked_work_unit)
      create_running_work_unit_for(work_unit_owner, member_jobs: [ work_unit_owner, work_unit_member ], kind: "merge_train")
      create_running_work_unit_for(work_unit_repairing, kind: "ci_failure")
      create_queued_work_unit_for(queued_repairing, kind: "ci_failure")

      expect(run(field: "attention", op: "is", value: "in_progress")).to contain_exactly(
        running,
        landing_running,
        running_rebase,
        running_merge_train,
        running_retry,
        running_ci_failure,
        work_unit_owner,
        work_unit_member,
        work_unit_repairing
      )
      expect(run(field: "attention", op: "is", value: "in_progress")).not_to include(manually_paused_running)
      expect(run(field: "attention", op: "is", value: "in_progress")).not_to include(queued_repairing)
    end

    it "in_progress: ignores legacy landing workflows" do
      stale_legacy = Factories.job_record(repository: repo, issue_number: 18, state: "landing")
      work_unit_owner = Factories.job_record(repository: repo, issue_number: 19, state: "landing")

      Workflow.create!(job: stale_legacy, trigger_kind: "auto_merge", state: "running")
      create_running_work_unit_for(work_unit_owner, kind: "auto_merge")

      expect(run(field: "attention", op: "is", value: "in_progress")).to contain_exactly(work_unit_owner)
    end

    it "queued: returns queued jobs and jobs whose latest workflow is queued" do
      queued = Factories.job_record(repository: repo, issue_number: 21, state: "queued")
      queued_rebase = Factories.job_record(repository: repo, issue_number: 22, state: "approved")
      queued_landing = Factories.job_record(repository: repo, issue_number: 23, state: "landing")
      Factories.job_record(repository: repo, issue_number: 24, state: "approved")
      running_rebase = Factories.job_record(repository: repo, issue_number: 25, state: "approved")
      superseded_queue = Factories.job_record(repository: repo, issue_number: 26, state: "approved")
      Factories.job_record(repository: repo, issue_number: 27, state: "queued", manual_paused: true, manual_paused_at: Time.current, manual_paused_by_user: user)

      create_queued_work_unit_for(queued_rebase, kind: "rebase")
      Workflow.create!(job: queued_landing, trigger_kind: "auto_merge", state: "queued")
      create_running_work_unit_for(running_rebase, kind: "rebase")
      create_queued_work_unit_for(superseded_queue, kind: "rebase")
      create_running_work_unit_for(superseded_queue, kind: "rebase", bypass_dedup: true)

      expect(run(field: "attention", op: "is", value: "queued")).to contain_exactly(
        queued,
        queued_rebase
      )
    end

    it "backlog: returns backlogged jobs" do
      backlogged = Factories.job_record(repository: repo, issue_number: 28, state: "backlog")
      infrastructure = Factories.job_record(repository: repo, issue_number: nil, kind: "main_grader", state: "backlog")
      Factories.job_record(repository: repo, issue_number: 29, state: "queued")

      expect(run(field: "attention", op: "is", value: "backlog")).to contain_exactly(backlogged)
      expect(run(field: "attention", op: "is", value: "backlog")).not_to include(infrastructure)
    end

    it "triaging: returns jobs currently being triaged" do
      triaging = Factories.job_record(repository: repo, issue_number: 38, state: "triaging")
      infrastructure = Factories.job_record(repository: repo, issue_number: nil, kind: "main_grader", state: "triaging")
      Factories.job_record(repository: repo, issue_number: 39, state: "queued")

      expect(run(field: "attention", op: "is", value: "triaging")).to contain_exactly(triaging)
      expect(run(field: "attention", op: "is", value: "triaging")).not_to include(infrastructure)
    end

    it "stale: excludes backlogged jobs solely aged past the stale window" do
      stale_queued = Factories.job_record(repository: repo, issue_number: 30, state: "queued")
      backlogged = Factories.job_record(repository: repo, issue_number: 31, state: "backlog")
      stale_queued.update!(updated_at: 8.days.ago)
      backlogged.update!(updated_at: 8.days.ago)

      expect(run(field: "attention", op: "is", value: "stale")).to contain_exactly(stale_queued)
    end

    it "paused: returns manually paused jobs and provider-availability-blocked jobs" do
      manual = Factories.job_record(repository: repo, issue_number: 30, state: "queued", manual_paused: true, manual_paused_at: Time.current, manual_paused_by_user: user)
      work_unit_paused = Factories.job_record(repository: repo, issue_number: 31, state: "running")
      landing_paused = Factories.job_record(repository: repo, issue_number: 32, state: "landing")
      repair_paused = Factories.job_record(repository: repo, issue_number: 37, state: "failed")
      Factories.job_record(repository: repo, issue_number: 33, state: "queued")
      create_blocked_work_unit_for(work_unit_paused, blocked_reason: "provider_availability")
      create_blocked_work_unit_for(landing_paused, kind: "auto_merge", blocked_reason: "provider_availability")
      create_blocked_work_unit_for(repair_paused, kind: "ci_failure", blocked_reason: "provider_availability")

      expect(run(field: "attention", op: "is", value: "paused")).to contain_exactly(manual, work_unit_paused, repair_paused)
    end

    it "paused: ignores legacy landing start-block artifacts" do
      stale_legacy = Factories.job_record(repository: repo, issue_number: 38, state: "landing")
      work_unit_paused = Factories.job_record(repository: repo, issue_number: 39, state: "running")

      Workflow.create!(
        job: stale_legacy,
        trigger_kind: "auto_merge",
        state: "running",
        artifacts: { "start_blocked_reason" => "workflow_admission_budget" }
      )
      create_blocked_work_unit_for(work_unit_paused, blocked_reason: "provider_availability")

      expect(run(field: "attention", op: "is", value: "paused")).to contain_exactly(work_unit_paused)
      expect(run(field: "has_start_blocked_reason", op: "is_true", value: nil)).to contain_exactly(work_unit_paused)
    end

    it "paused: excludes jobs blocked only for a dependency-wait reason" do
      genuinely_paused = Factories.job_record(repository: repo, issue_number: 40, state: "running")
      create_blocked_work_unit_for(genuinely_paused, blocked_reason: "provider_availability")

      WorkUnit::DEPENDENCY_BLOCKED_REASONS.each_with_index do |reason, index|
        dependency_waiting = Factories.job_record(repository: repo, issue_number: 41 + index, state: "approved")
        create_blocked_work_unit_for(dependency_waiting, blocked_reason: reason)

        result = run(field: "attention", op: "is", value: "paused")
        expect(result).not_to include(dependency_waiting), "expected #{reason.inspect}-blocked job to be excluded from paused"
      end

      expect(run(field: "attention", op: "is", value: "paused")).to contain_exactly(genuinely_paused)
    end

    it "paused: excludes jobs blocked for ordinary scheduling-contention reasons" do
      genuinely_paused = Factories.job_record(repository: repo, issue_number: 60, state: "running")
      create_blocked_work_unit_for(genuinely_paused, blocked_reason: "manual_pause")

      non_pause_reasons = WorkUnit::BLOCKED_REASONS - WorkUnit::PAUSE_BLOCKED_REASONS
      non_pause_reasons.each_with_index do |reason, index|
        not_paused = Factories.job_record(repository: repo, issue_number: 61 + index, state: "approved")
        create_blocked_work_unit_for(not_paused, blocked_reason: reason)

        result = run(field: "attention", op: "is", value: "paused")
        expect(result).not_to include(not_paused), "expected #{reason.inspect}-blocked job to be excluded from paused"
      end

      expect(run(field: "attention", op: "is", value: "paused")).to contain_exactly(genuinely_paused)
    end

    it "queued: excludes jobs with a running infrastructure workflow (e.g. main_grader)" do
      plain_queued = Factories.job_record(repository: repo, issue_number: 30, state: "queued")
      grader_running = Factories.job_record(repository: repo, issue_number: 31, state: "queued")
      grader_done = Factories.job_record(repository: repo, issue_number: 32, state: "queued")

      create_running_work_unit_for(grader_running, kind: "main_grader")
      Workflow.create!(job: grader_done, trigger_kind: "main_grader", state: "succeeded")

      expect(run(field: "attention", op: "is", value: "queued")).to contain_exactly(
        plain_queued,
        grader_done
      )
    end

    it "in_progress: includes queued jobs with a running infrastructure workflow" do
      grader_running = Factories.job_record(repository: repo, issue_number: 33, state: "queued")
      plain_queued = Factories.job_record(repository: repo, issue_number: 34, state: "queued")

      create_running_work_unit_for(grader_running, kind: "main_grader")

      expect(run(field: "attention", op: "is", value: "in_progress")).to include(grader_running)
      expect(run(field: "attention", op: "is", value: "in_progress")).not_to include(plain_queued)
    end

    it "queued: excludes queued jobs with running infrastructure WorkUnit membership" do
      grader_running = Factories.job_record(repository: repo, issue_number: 35, state: "queued")
      plain_queued = Factories.job_record(repository: repo, issue_number: 36, state: "queued")
      create_running_work_unit_for(grader_running, kind: "main_grader")

      expect(run(field: "attention", op: "is", value: "queued")).to contain_exactly(plain_queued)
      expect(run(field: "attention", op: "is", value: "in_progress")).to include(grader_running)
    end

    it "inbox: returns only actionable review, repair, and idle feedback jobs" do
      failed = Factories.job_record(repository: repo, issue_number: 11, state: "failed")
      implemented = Factories.job_record(repository: repo, issue_number: 12, state: "implemented")
      invalid = Factories.job_record(repository: repo, issue_number: 13, state: "triaging", validity: "duplicate")
      landing_failed = Factories.job_record(
        repository: repo,
        issue_number: 18,
        state: "approved",
        landing_failure_reason: "auto_merge: required grader failed"
      )
      unread_feedback = Factories.job_record(
        repository: repo,
        issue_number: 14,
        state: "approved",
        last_seen_comment_at: 5.minutes.ago,
        last_feedback_addressed_at: 10.minutes.ago
      )
      active_failed = Factories.job_record(repository: repo, issue_number: 19, state: "failed")
      active_implemented = Factories.job_record(repository: repo, issue_number: 20, state: "implemented")
      repairing_failed = Factories.job_record(repository: repo, issue_number: 21, state: "failed")
      Factories.job_record(repository: repo, issue_number: 15, state: "queued")
      Factories.job_record(
        repository: repo,
        issue_number: 16,
        state: "running",
        last_seen_comment_at: 5.minutes.ago,
        last_feedback_addressed_at: 10.minutes.ago
      )
      Factories.job_record(repository: repo, issue_number: 17, state: "triaging", triaging_reason: "pending_epic_ref")
      create_running_work_unit_for(active_failed, kind: "manual")
      create_queued_work_unit_for(active_implemented, kind: "manual")
      create_running_work_unit_for(repairing_failed, kind: "ci_failure")

      expect(run(field: "attention", op: "is", value: "inbox")).to contain_exactly(
        failed,
        implemented,
        invalid,
        landing_failed,
        unread_feedback
      )
    end

    it "inbox: leaves approval eligibility to its separate editable chip" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "acme", name: "other-widgets")
      mine = Factories.job_record(repository: repo, issue_number: 51, state: "implemented")
      theirs = Factories.job_record(repository: other_repo, issue_number: 52, state: "implemented", owner_user: other_user)

      expect(run(field: "attention", op: "is", value: "inbox", scope: Job.all)).to contain_exactly(mine, theirs)
      expect(run_inbox_with_eligibility(scope: Job.all)).to contain_exactly(mine)
    end

    it "inbox: includes the operator's own NULL-owner jobs but not other users' (effective ownership)" do
      # Legacy data: jobs created before owner_user_id was populated have a
      # NULL owner. The inbox must still surface the operator's own unowned
      # jobs (fall back to creator) while excluding other users' unowned jobs.
      mine = Factories.job_record(repository: repo, issue_number: 53, state: "implemented")
      mine.update_column(:owner_user_id, nil)

      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "acme", name: "other-nulls")
      theirs = Factories.job_record(repository: other_repo, issue_number: 54, state: "implemented", user: other_user)
      theirs.update_column(:owner_user_id, nil)

      result = run_inbox_with_eligibility(scope: Job.all)
      expect(result).to include(mine)
      expect(result).not_to include(theirs)
    end

    it "inbox: includes jobs owned by others when the review policy makes the user an eligible approver" do
      two_person_repo = Factories.repository(user: user, owner: "acme", name: "two-person-inbox", review_policy: "two_person")
      other_user = Factories.user
      not_mine_but_eligible = Factories.job_record(
        repository: two_person_repo, issue_number: 61, state: "implemented",
        user: other_user, owner_user: other_user
      )

      result = run_inbox_with_eligibility(scope: Job.all)
      expect(result).to include(not_mine_but_eligible)
    end

    it "inbox: excludes a job the user raw-created but does not own under two_person (mirrors approval eligibility, not raw creation)" do
      two_person_repo = Factories.repository(user: user, owner: "acme", name: "two-person-inbox-creator", review_policy: "two_person")
      other_user = Factories.user
      created_by_me_owned_by_other = Factories.job_record(
        repository: two_person_repo, issue_number: 62, state: "implemented",
        user: user, owner_user: other_user
      )

      result = run_inbox_with_eligibility(scope: Job.all)
      expect(result).not_to include(created_by_me_owned_by_other)
    end

    it "inbox: includes jobs owned by others when the user is a repository final approver under final_say" do
      final_say_repo = Factories.repository(user: user, owner: "acme", name: "final-say-inbox", review_policy: "final_say")
      RepositoryFinalApprover.create!(repository: final_say_repo, user: user)
      other_user = Factories.user
      eligible_via_final_say = Factories.job_record(
        repository: final_say_repo, issue_number: 63, state: "implemented",
        user: other_user, owner_user: other_user
      )

      result = run_inbox_with_eligibility(scope: Job.all)
      expect(result).to include(eligible_via_final_say)
    end

    it "inbox: excludes jobs owned by others under final_say when the user is not a final approver" do
      final_say_repo = Factories.repository(user: user, owner: "acme", name: "final-say-inbox-ineligible", review_policy: "final_say")
      other_user = Factories.user
      not_eligible = Factories.job_record(
        repository: final_say_repo, issue_number: 64, state: "implemented",
        user: other_user, owner_user: other_user
      )

      result = run_inbox_with_eligibility(scope: Job.all)
      expect(result).not_to include(not_eligible)
    end

    # Regression: Jobs with a rebase waiting on the in-flight workflow limit,
    # or still finishing review steps, counted as busy and vanished from the
    # approval folders, though the approve action accepts them.
    # Regression: Jobs whose rebase waited on the in-flight workflow limit, or
    # that were still finishing review steps, counted as busy and vanished
    # from the approval folders, though the approve action and the Review
    # workspace both accepted them.
    it "awaiting_approval: holds exactly the Jobs the approve action accepts, whatever work is in flight" do
      repo.update_columns(auto_merge_enabled: true)
      ready = Factories.job_record(repository: repo, issue_number: 40, state: "implemented")
      waiting_rebase = Factories.job_record(repository: repo, issue_number: 41, state: "implemented")
      running_work = Factories.job_record(repository: repo, issue_number: 42, state: "implemented")
      queued_feedback = Factories.job_record(repository: repo, issue_number: 43, state: "implemented")
      paused = Factories.job_record(repository: repo, issue_number: 44, state: "implemented")
      investigation = Factories.job_record(repository: repo, issue_number: 46, state: "implemented")
      already_approved = Factories.job_record(repository: repo, issue_number: 47, state: "implemented")
      Factories.job_record(repository: repo, issue_number: 45, state: "approved")

      create_queued_work_unit_for(waiting_rebase, kind: "rebase").update_columns(state: "blocked")
      create_running_work_unit_for(running_work, kind: "initial")
      create_queued_work_unit_for(queued_feedback, kind: "pr_comment")
      paused.update_columns(manual_paused: true)
      investigation.update_columns(investigation: true)
      JobApproval.create!(job: already_approved, user: user, approved_at: Time.current)

      result = run(field: "attention", op: "is", value: "awaiting_approval")
      expect(result).to contain_exactly(ready, waiting_rebase, running_work, queued_feedback)
      expect(Job.where(user: user, state: "implemented").select { |job| Jobs::Approvable.approvable_by?(job, user) } - [ already_approved ])
        .to match_array(result)
    end

    it "matches the dependency chip and Blocked counts to execution, overrides and landing" do
      parent = Factories.job_record(repository: repo, state: "implemented", branch_name: "base", pr_number: 7)
      child = Factories.job_record(repository: repo)
      JobDependency.create!(job: child, depends_on_job: parent, source: "manual")
      check = lambda do |expected|
        blocked = run(field: "attention", op: "is", value: "blocked")
        expect(blocked.count).to eq(expected.size)
        expect(blocked).to match_array(expected)
        expect(run(field: "has_blocked_deps", op: "is_true", value: nil)).to match_array(expected)
        expect(run(field: "has_blocked_deps", op: "is_false", value: nil)).to match_array([ parent, child ] - expected)
      end
      check.call([ child ])
      parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider, head_sha: "a" * 40)
      check.call([])
      parent.update_columns(approval_withdrawn_at: Time.current)
      check.call([ child ])
      child.update_columns(dependencies_overridden_at: Time.current)
      check.call([])
      parent.update_columns(approval_withdrawn_at: nil)
      child.update_columns(state: "implemented", dependencies_overridden_at: nil)
      check.call([ child ])
      parent.update_columns(state: "closed", closure_reason: "pr_merged")
      check.call([])
    end

    it "retains explicit closed, landed and unresolved gates through successful closure" do
      parent = Factories.job_record(repository: repo, state: "running")
      closed, landed, pending = 3.times.map { Factories.job_record(repository: repo) }
      JobDependency.create!(job: closed, depends_on_job: parent, source: "manual", satisfaction_mode: "closed")
      JobDependency.create!(job: landed, depends_on_job: parent, source: "manual", satisfaction_mode: "landed")
      JobDependency.create!(job: pending, source: "parsed", unresolved_owner: repo.owner, unresolved_repo: repo.name, unresolved_number: 123)
      blocked = -> { run(field: "attention", op: "is", value: "blocked") }
      expect(blocked.call).to contain_exactly(closed, landed, pending)
      parent.update_columns(state: "closed", closure_reason: "pr_merged")
      expect(blocked.call).to contain_exactly(landed, pending)
      parent.update_columns(landed_sha: "abc")
      expect(blocked.call).to contain_exactly(pending)
      Factories.epic(repository: repo, github_issue_url: "https://github.com/#{repo.owner}/#{repo.name}/issues/123", state: "done")
      expect(blocked.call).to be_empty
    end

    it "matches both blocked filters to open sibling branches despite a stale dedicated fan-in reason" do
      epic = Factories.epic(repository: repo, state: "in_progress")
      child = Factories.job_record(repository: repo, epic: epic)
      parents = %w[approved landing].map.with_index do |state, index|
        parent = Factories.job_record(repository: repo, epic: epic, state: state, branch_name: "base-#{index}", pr_number: index + 10)
        parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider, head_sha: "a" * 40)
        Factories.legacy_job_dependency(job: child, depends_on_job: parent)
        parent
      end
      create_blocked_work_unit_for(child, blocked_reason: StepDispatcher::FAN_IN_BLOCK_REASON)
      check = lambda do |expected|
        expect(run(field: "attention", op: "is", value: "blocked")).to match_array(expected)
        expect(run(field: "has_blocked_deps", op: "is_true", value: nil)).to match_array(expected)
      end
      check.call([ child ])
      child.update_columns(dependencies_overridden_at: Time.current)
      check.call([])
      child.update_columns(dependencies_overridden_at: nil)
      parents.last.update_columns(state: "closed", closure_reason: "pr_merged")
      check.call([])
    end

    it "keeps a recorded fan-in wait until a prerequisite lands or dependencies are overridden" do
      child = Factories.job_record(repository: repo)
      parents = 2.times.map do |index|
        parent = Factories.job_record(repository: repo, state: "implemented", branch_name: "base-#{index}", pr_number: index + 10)
        parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider, head_sha: "a" * 40)
        JobDependency.create!(job: child, depends_on_job: parent, source: "manual")
        parent
      end
      unit = create_blocked_work_unit_for(child, blocked_reason: StepDispatcher::STACK_BLOCK_REASON)
      unit.update_columns(blocked_details: { "kind" => "fan_in_base_unavailable" })
      blocked = -> { run(field: "attention", op: "is", value: "blocked") }
      expect(blocked.call).to contain_exactly(child)
      expect(run(field: "has_blocked_deps", op: "is_true", value: nil)).to contain_exactly(child)
      child.update_columns(dependencies_overridden_at: Time.current)
      expect(blocked.call).to be_empty
      child.update_columns(dependencies_overridden_at: nil)
      parents.first.update_columns(state: "closed", closure_reason: "pr_merged")
      expect(blocked.call).to be_empty
    end

    it "blocked: clears stale dependency waits while retaining an independent WorkUnit stall" do
      parent = Factories.job_record(repository: repo, state: "running")
      child = Factories.job_record(repository: repo)
      JobDependency.create!(job: child, depends_on_job: parent, source: "manual")
      unit = create_blocked_work_unit_for(child, blocked_reason: "stack_dependencies_not_ready")
      blocked = -> { run(field: "attention", op: "is", value: "blocked") }
      expect(blocked.call).to contain_exactly(child)
      child.update_columns(dependencies_overridden_at: Time.current)
      expect(blocked.call).to be_empty
      unit.update_columns(blocked_reason: "main_branch_health")
      expect(blocked.call).to contain_exactly(child)
    end

    it "blocked: excludes jobs with active (running or queued) workflows" do
      # Genuinely blocked: unmergeable PR, no active workflow
      blocked_pr = Factories.job_record(repository: repo, issue_number: 61, state: "approved", pr_mergeable: false)

      # Not blocked: unmergeable PR, but a running workflow is actively fixing it
      running_workflow = Factories.job_record(repository: repo, issue_number: 62, state: "running", pr_mergeable: false)
      create_running_work_unit_for(running_workflow, kind: "auto_merge")

      # Not blocked: unmergeable PR, but a queued workflow is about to run
      queued_workflow = Factories.job_record(repository: repo, issue_number: 63, state: "approved", pr_mergeable: false)
      create_queued_work_unit_for(queued_workflow, kind: "rebase")

      # Not blocked: PR is mergeable
      Factories.job_record(repository: repo, issue_number: 64, state: "approved", pr_mergeable: true)

      expect(run(field: "attention", op: "is", value: "blocked")).to contain_exactly(blocked_pr)
    end

    it "blocked: claims a running Job whose WorkUnit is blocked for a non-pause reason" do
      # The stranded shape: job.state is "running" and the Workflow is
      # mid-chain, but the WorkUnit is blocked so nothing executes. Before
      # this branch existed the Job appeared in NO folder -- "In progress"
      # subtracts every blocked WorkUnit, "Paused" only claims
      # PAUSE_BLOCKED_REASONS, and "Queued" needs job.state == "queued".
      stalled = Factories.job_record(repository: repo, issue_number: 71, state: "running")
      create_blocked_work_unit_for(stalled, blocked_reason: "main_branch_health")

      # A genuine pause belongs to "Paused", not here.
      paused = Factories.job_record(repository: repo, issue_number: 72, state: "running")
      create_blocked_work_unit_for(paused, blocked_reason: "manual_pause")

      results = run(field: "attention", op: "is", value: "blocked")

      expect(results).to include(stalled)
      expect(results).not_to include(paused)
    end

    it "inbox: claims an approved Job whose upstream reviewer requested changes" do
      # Landing queue drops this Job on purpose (it is no longer queued to
      # land), and before this branch nothing else picked it up -- an
      # approved Job with a mergeable PR matched no folder at all.
      requested = Factories.job_record(repository: repo, issue_number: 74, state: "approved")
      requested.update!(needs_attention: true,
                        needs_attention_reason: Job::REQUESTED_CHANGES_ATTENTION_REASON,
                        needs_attention_since: 6.weeks.ago)

      expect(run(field: "attention", op: "is", value: "inbox")).to include(requested)
      expect(run(field: "attention", op: "is", value: "landing_queue")).not_to include(requested)
    end

    it "inbox: claims an approved Job with unapplied chat feedback" do
      unapplied = Factories.job_record(repository: repo, issue_number: 75, state: "approved")
      unapplied.update!(needs_attention: true,
                        needs_attention_reason: Job::UNAPPLIED_FEEDBACK_ATTENTION_REASON,
                        needs_attention_since: 1.hour.ago)

      expect(run(field: "attention", op: "is", value: "inbox")).to include(unapplied)
      expect(run(field: "attention", op: "is", value: "landing_queue")).not_to include(unapplied)
    end

    it "in_progress: does not claim a running Job whose WorkUnit is blocked" do
      stalled = Factories.job_record(repository: repo, issue_number: 73, state: "running")
      create_blocked_work_unit_for(stalled, blocked_reason: "main_branch_health")

      expect(run(field: "attention", op: "is", value: "in_progress")).not_to include(stalled)
    end

    it "just_failed: returns failed jobs that require operator action" do
      failed = Factories.job_with_run(repository: repo, issue_number: 1)
      failed.update!(state: "failed")
      landing_failed = Factories.job_record(
        repository: repo,
        issue_number: 3,
        state: "implemented",
        landing_failure_reason: "auto_merge: required grader failed"
      )
      merge_train_failed = Factories.job_record(
        repository: repo,
        issue_number: 4,
        state: "approved",
        landing_failure_reason: "merge_train failed"
      )
      landing_retrying = Factories.job_record(
        repository: repo,
        issue_number: 6,
        state: "approved",
        landing_failure_code: LandingFailureCode::LANDING_START_BLOCKED,
        landing_failure_reason: "landing start blocked: workflow admission budget"
      )
      repair_running = Factories.job_record(repository: repo, issue_number: 7, state: "failed")
      repair_blocked = Factories.job_record(repository: repo, issue_number: 8, state: "failed")
      Factories.job_record(
        repository: repo,
        issue_number: 5,
        state: "closed",
        landing_failure_reason: "old landing failure"
      )
      Factories.job_with_run(repository: repo, issue_number: 2)
      create_running_work_unit_for(repair_running, kind: "ci_failure")
      create_blocked_work_unit_for(repair_blocked, kind: "ci_failure")

      expect(run(field: "attention", op: "is", value: "just_failed")).to contain_exactly(failed)
      expect(run(field: "attention", op: "is", value: "just_failed")).not_to include(landing_failed, merge_train_failed, landing_retrying, repair_running, repair_blocked)
    end

    it "has_landing_failure: returns open jobs with a substantive landing failure reason" do
      landing_failed = Factories.job_record(
        repository: repo,
        issue_number: 41,
        state: "approved",
        landing_failure_reason: "auto_merge: required grader failed"
      )
      closed_landing_failure = Factories.job_record(
        repository: repo,
        issue_number: 42,
        state: "closed",
        landing_failure_reason: "old landing failure"
      )
      landing_retrying = Factories.job_record(
        repository: repo,
        issue_number: 44,
        state: "approved",
        landing_failure_code: LandingFailureCode::LANDING_START_BLOCKED,
        landing_failure_reason: "landing start blocked: workflow admission budget"
      )
      healthy = Factories.job_record(repository: repo, issue_number: 43, state: "approved")

      expect(run(field: "has_landing_failure", op: "is_true", value: nil)).to contain_exactly(landing_failed)
      expect(run(field: "has_landing_failure", op: "is_false", value: nil)).to contain_exactly(
        closed_landing_failure,
        landing_retrying,
        healthy
      )
    end

    it "merged_this_week: returns recently-merged closed threads" do
      merged = Factories.job_with_run(repository: repo, issue_number: 1)
      merged.update!(state: "closed", closure_reason: "pr_merged", finished_at: 2.days.ago)
      Factories.job_with_run(repository: repo, issue_number: 2)

      expect(run(field: "attention", op: "is", value: "merged_this_week")).to contain_exactly(merged)
    end

    it "waiting_for_upstream: returns jobs with an open upstream-export or promotion PR link" do
      pending_export = Factories.job_record(repository: repo, issue_number: 60)
      JobPrLink.record!(job: pending_export, role: JobPrLink::ROLE_UPSTREAM_EXPORT, source_ref: "syrus/direct-60", target_ref: "main", metadata: { "pr_state" => "open" })
      merged_export = Factories.job_record(repository: repo, issue_number: 61)
      JobPrLink.record!(job: merged_export, role: JobPrLink::ROLE_UPSTREAM_EXPORT, source_ref: "syrus/direct-61", target_ref: "main", metadata: { "pr_state" => "merged" })
      Factories.job_record(repository: repo, issue_number: 62)

      expect(run(field: "attention", op: "is", value: "waiting_for_upstream")).to contain_exactly(pending_export)
    end

    it "delivery_needs_attention: returns jobs whose upstream/promotion PR closed without merging" do
      closed_without_merge = Factories.job_record(repository: repo, issue_number: 63)
      JobPrLink.record!(job: closed_without_merge, role: JobPrLink::ROLE_PROMOTION, source_ref: "develop", target_ref: "main", metadata: { "pr_state" => "closed" })
      open_promotion = Factories.job_record(repository: repo, issue_number: 64)
      JobPrLink.record!(job: open_promotion, role: JobPrLink::ROLE_PROMOTION, source_ref: "develop", target_ref: "main", metadata: { "pr_state" => "open" })

      expect(run(field: "attention", op: "is", value: "delivery_needs_attention")).to contain_exactly(closed_without_merge)
    end

    it "promotion_pending: returns locally-landed jobs a promotion-enabled repository hasn't promoted yet" do
      allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).and_call_original
      allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(<<~YAML)
        delivery:
          tracks:
            default:
              branch: develop
            hotfix:
              branch: main
          promotion:
            enabled: true
      YAML
      landed_unpromoted = Factories.job_record(repository: repo, issue_number: 65, state: "closed", closure_reason: "pr_merged")
      landed_promoted = Factories.job_record(repository: repo, issue_number: 66, state: "closed", closure_reason: "pr_merged")
      JobPrLink.record!(job: landed_promoted, role: JobPrLink::ROLE_PROMOTION, source_ref: "develop", target_ref: "main", metadata: { "pr_state" => "open" })
      Factories.job_record(repository: repo, issue_number: 67, state: "approved")

      expect(run(field: "attention", op: "is", value: "promotion_pending")).to contain_exactly(landed_unpromoted)
    end

    it "promotion_pending: returns locally-landed jobs on a non-default track under hotfix-sync" do
      allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).and_call_original
      allow_any_instance_of(RepositoryBareClone).to receive(:read_from_default_branch).with(".syrus.yml").and_return(<<~YAML)
        delivery:
          tracks:
            default:
              branch: develop
            hotfix:
              branch: main
          hotfix_sync:
            enabled: true
      YAML
      landed_hotfix = Factories.job_record(repository: repo, issue_number: 68, state: "closed", closure_reason: "pr_merged", delivery_track: "hotfix")

      expect(run(field: "attention", op: "is", value: "promotion_pending")).to contain_exactly(landed_hotfix)
    end

    it "promotion_pending: returns nothing for repositories with no promotion/hotfix_sync configured" do
      Factories.job_record(repository: repo, issue_number: 69, state: "closed", closure_reason: "pr_merged")

      expect(run(field: "attention", op: "is", value: "promotion_pending")).to be_empty
    end

    it "investigations: returns open investigation jobs, regardless of state, but excludes closed or non-investigation jobs" do
      awaiting_review = Factories.job_record(repository: repo, issue_number: nil, kind: "direct", investigation: true, state: "implemented")
      still_running = Factories.job_record(repository: repo, issue_number: nil, kind: "direct", investigation: true, state: "running")
      Factories.job_record(repository: repo, issue_number: nil, kind: "direct", investigation: true, state: "closed", closure_reason: "investigation_reported")
      Factories.job_record(repository: repo, issue_number: nil, kind: "direct", investigation: false, state: "implemented")

      expect(run(field: "attention", op: "is", value: "investigations")).to contain_exactly(awaiting_review, still_running)
    end

    it "inbox: includes an open, implemented investigation job now that it no longer auto-closes" do
      investigation_awaiting_review = Factories.job_record(repository: repo, issue_number: nil, kind: "direct", investigation: true, state: "implemented")

      expect(run(field: "attention", op: "is", value: "inbox")).to contain_exactly(investigation_awaiting_review)
    end
  end

  describe "job_type" do
    it "is:user returns only user-facing jobs (issue, direct) and excludes main_grader and deploy" do
      issue_job   = Factories.job_record(repository: repo, issue_number: 1, kind: "issue")
      direct_job  = Factories.job_record(repository: repo, issue_number: nil, kind: "direct")
      Factories.job_record(repository: repo, issue_number: nil, kind: "main_grader")
      Factories.job_record(repository: repo, issue_number: nil, kind: "deploy")

      expect(run(field: "job_type", op: "is", value: "user")).to contain_exactly(issue_job, direct_job)
    end

    it "is:system returns main_grader and deploy jobs" do
      Factories.job_record(repository: repo, issue_number: 1, kind: "issue")
      grader_job  = Factories.job_record(repository: repo, issue_number: nil, kind: "main_grader")
      deploy_job  = Factories.job_record(repository: repo, issue_number: nil, kind: "deploy")

      expect(run(field: "job_type", op: "is", value: "system")).to contain_exactly(grader_job, deploy_job)
    end

    it "is_not:user returns system jobs including main_grader and deploy" do
      Factories.job_record(repository: repo, issue_number: 1, kind: "issue")
      grader_job  = Factories.job_record(repository: repo, issue_number: nil, kind: "main_grader")
      deploy_job  = Factories.job_record(repository: repo, issue_number: nil, kind: "deploy")

      expect(run(field: "job_type", op: "is_not", value: "user")).to contain_exactly(grader_job, deploy_job)
    end
  end
end
