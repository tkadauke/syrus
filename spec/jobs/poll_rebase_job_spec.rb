require "rails_helper"
require "ostruct"

RSpec.describe PollRebaseJob, :ci_only do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let_it_be(:job) { Factories.job(user: user, repository: repository, issue_number: 42, pr_number: 7, branch_name: "syrus/issue-42-1") }

  # Build a Sawyer-ish PR resource using OpenStruct so the job can call
  # pr.merged, pr.state, pr.mergeable, pr.head.repo.full_name, etc.
  def pr_resource(merged: false, state: "open", mergeable: false,
                  head_repo: "acme/widgets", base_repo: "acme/widgets",
                  head_sha: "abc", base_ref: "main", base_sha: "base")
    head = OpenStruct.new(repo: OpenStruct.new(full_name: head_repo), ref: "syrus/issue-42-1", sha: head_sha)
    base = OpenStruct.new(repo: OpenStruct.new(full_name: base_repo), ref: base_ref, sha: base_sha)
    OpenStruct.new(merged: merged, state: state, mergeable: mergeable, head: head, base: base)
  end

  def stub_pr(pr)
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_return(pr)
    allow_any_instance_of(GithubClient).to receive(:branch_head_sha).and_return("base")
  end

  describe "happy path" do
    it "delays autonomous polling while the persisted rate limit is exhausted" do
      user.update!(
        gh_rate_limit_remaining: 0,
        gh_rate_limit_reset_at: 30.minutes.from_now,
        gh_rate_limit_observed_at: Time.current
      )

      expect_any_instance_of(GithubClient).not_to receive(:pull_request)

      expect {
        described_class.perform_now(job.id)
      }.to have_enqueued_job(described_class).with(job.id, bypass_cache: false)
    end

    it "treats TooManyRequests as coordinated autonomous poll backoff" do
      allow_any_instance_of(GithubClient).to receive(:pull_request).and_raise(Octokit::TooManyRequests.new)

      expect {
        described_class.perform_now(job.id)
      }.to have_enqueued_job(described_class).with(job.id, bypass_cache: false)
    end

    it "materializes a patient rebase when the PR is unmergeable and we own the head" do
      stub_pr(pr_resource(mergeable: false))

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)

      workflow = job.workflows.where(trigger_kind: "rebase").last
      expect(workflow.work_unit).to have_attributes(
        state: "blocked",
        blocked_reason: WorkUnits::Gates::PatientRebase::REASON
      )
    end

    it "retries only mergeability persistence and dispatches one rebase" do
      resource = pr_resource(mergeable: false)
      attempts = 0
      stub_pr(resource)
      allow(PollingPersistenceRetry).to receive(:sleep)
      allow_any_instance_of(Job).to receive(:update!).and_wrap_original do |original, *args|
        next original.call(*args) unless original.receiver.id == job.id

        attempts += 1
        raise ActiveRecord::LockWaitTimeout, "lock wait timed out" if attempts == 1

        original.call(*args)
      end
      expect_any_instance_of(GithubClient).to receive(:pull_request).once.and_return(resource)

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)

      expect(attempts).to be > 1
      expect(job.reload.mergeability_checked_at).to be_present
    end

    it "stores the live PR base on the rebase workflow" do
      stub_pr(pr_resource(mergeable: false, base_ref: "syrus/parent", base_sha: "parent-sha"))

      described_class.perform_now(job.id)

      workflow = job.workflows.where(trigger_kind: "rebase").last
      expect(workflow.artifact("rebase_base_branch")).to eq("syrus/parent")
      expect(workflow.artifact("rebase_base_sha")).to eq("parent-sha")
    end

    it "creates one stack_rebase workflow when the unmergeable job has stack children" do
      Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 43,
        pr_number: 8,
        branch_name: "syrus/issue-43-2",
        parent_job: job
      )
      stub_pr(pr_resource(mergeable: false))

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "stack_rebase").count }.by(1)

      expect(job.workflows.where(trigger_kind: "rebase")).to be_empty
      workflow = job.workflows.where(trigger_kind: "stack_rebase").last
      expect(workflow.work_unit).to be_present
      expect(workflow.steps.pluck(:kind)).to eq(
        %w[ stack_auto_rebase stack_agent_rebase stack_force_push ]
      )
    end

    it "does not automatically stack rebase while an Epic child has not produced a PR branch" do
      epic = Factories.epic(user: user, repository: repository)
      job.update!(epic: epic)
      Factories.job_record(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 43,
        pr_number: 8,
        branch_name: "syrus/issue-43-2",
        parent_job: job,
        state: "implemented"
      )
      Factories.job_record(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: 44,
        state: "running"
      )
      stub_pr(pr_resource(mergeable: false))

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "stack_rebase").count }
    end
  end

  describe "persisting last-known mergeability for the show page" do
    before { job }   # force initial Run creation before assertions

    it "stamps pr_mergeable + checked_at on every check (true)" do
      stub_pr(pr_resource(mergeable: true))
      freeze_time do
        described_class.perform_now(job.id)
        expect(job.reload.pr_mergeable).to be true
        expect(job.pr_mergeable_checked_at).to eq(Time.current)
      end
    end

    it "stamps pr_mergeable + checked_at on every check (false)" do
      stub_pr(pr_resource(mergeable: false))
      described_class.perform_now(job.id)
      expect(job.reload.pr_mergeable).to be false
      expect(job.pr_mergeable_checked_at).to be_present
    end

    it "stamps pr_mergeable=nil when GitHub is still computing" do
      stub_pr(pr_resource(mergeable: nil))
      described_class.perform_now(job.id)
      expect(job.reload.pr_mergeable).to be_nil
      expect(job.pr_mergeable_checked_at).to be_present
    end

    it "still stamps when the PR is merged or closed (so the badge surfaces the terminal state)" do
      stub_pr(pr_resource(merged: true, state: "closed", mergeable: true))
      described_class.perform_now(job.id)
      expect(job.reload.pr_mergeable_checked_at).to be_present
    end
  end

  describe "skips" do
    # Force the job (and its auto-created initial Run) into existence
    # BEFORE each assertion's `expect { ... }.to change(Run, :count)`
    # block — otherwise lazy let-creation makes the initial Run look
    # like it was created by perform_now.
    before { job }

    it "skips when the PR has already merged" do
      stub_pr(pr_resource(merged: true, state: "closed"))
      expect { described_class.perform_now(job.id) }.not_to change(Run, :count)
    end

    it "skips when the PR was closed without merging" do
      stub_pr(pr_resource(state: "closed"))
      expect { described_class.perform_now(job.id) }.not_to change(Run, :count)
    end

    it "skips when GitHub hasn't computed mergeability yet (mergeable: nil)" do
      stub_pr(pr_resource(mergeable: nil))
      expect { described_class.perform_now(job.id) }.not_to change(Run, :count)
    end

    it "skips when the PR is mergeable" do
      stub_pr(pr_resource(mergeable: true))
      expect { described_class.perform_now(job.id) }.not_to change(Run, :count)
    end

    it "skips when the head is in a fork (different repo from base)" do
      stub_pr(pr_resource(mergeable: false, head_repo: "fork/widgets", base_repo: "acme/widgets"))
      expect { described_class.perform_now(job.id) }.not_to change(Run, :count)
    end

    # Regression: a closed Job (e.g. a preempted external-PR tracker
    # someone manually "check now"s, or the poller catching up before a
    # terminal PR state has been observed) reaching this far used to call
    # RebaseWorkflowSelector.instantiate for a closed Job, which
    # Workflow#job_must_be_open_on_create rejects with
    # ActiveRecord::RecordInvalid.
    it "does not raise or schedule a rebase Workflow/WorkUnit for a closed Job with an open, unmergeable PR" do
      job.update!(state: "closed", closure_reason: "preempted", finished_at: Time.current)
      stub_pr(pr_resource(mergeable: false))

      expect {
        described_class.perform_now(job.id)
      }.to change(Workflow, :count).by(0).and change(WorkUnit, :count).by(0)

      expect(job.reload).to be_closed
      expect(job.closure_reason).to eq("preempted")
    end

    it "skips instead of creating a cancelled rebase workflow when stack dependencies are not ready" do
      parent = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 41,
        state: "implemented",
        branch_name: "syrus/issue-41-1",
        pr_number: 6
      )
      job.dependencies.create!(depends_on_job: parent, source: "manual")
      stub_pr(pr_resource(mergeable: false))

      expect(job.reload).not_to be_dependencies_satisfied_for_execution

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "skips instead of creating a cancelled rebase workflow when a dependency was cancelled" do
      parent = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: 41,
        state: "closed",
        closure_reason: "cancelled",
        branch_name: "syrus/issue-41-1",
        pr_number: 6
      )
      job.dependencies.create!(depends_on_job: parent, source: "manual")
      stub_pr(pr_resource(mergeable: false))

      expect(job.reload).to be_dependencies_failed_for_execution

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "skips instead of creating a cancelled rebase workflow when the job is not ready for execution" do
      job.update!(validity: "duplicate", invalidation_reason: "chaos", invalidation_evidence: "test")
      stub_pr(pr_resource(mergeable: false))

      expect(job.reload).not_to be_ready_for_execution

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "skips when a rebase Workflow is already active on this Job" do
      stub_pr(pr_resource(mergeable: false))
      workflow = Workflows::Rebase.instantiate(job: job)
      attach_work_unit(workflow, state: "queued")
      workflow.first_step.runs.create!(job: job, trigger_kind: "rebase", agent_provider: job.agent_provider)
      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "ignores a stale queued rebase Workflow that never got a Run" do
      stub_pr(pr_resource(mergeable: false))
      Workflow.create!(job: job, trigger_kind: "rebase", state: "queued")

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
    end

    it "skips when the latest no-op rebase already covered the same head/base" do
      stub_pr(pr_resource(mergeable: false))
      Workflows::Rebase.instantiate(job: job).update!(
        state: "succeeded",
        artifacts: {
          "auto_rebase_result" => {
            "reason" => "rebased",
            "changed" => false,
            "post_sha" => "abc",
            "base_sha" => "base"
          }
        }
      )

      expect {
        described_class.perform_now(job.id)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "does not treat a no-op rebase as covering the current PR when the live base branch advanced" do
      stub_pr(pr_resource(mergeable: false, base_sha: "old-base"))
      allow_any_instance_of(GithubClient).to receive(:branch_head_sha).with("acme/widgets", "main").and_return("new-live-base")
      Workflows::Rebase.instantiate(job: job).update!(
        state: "succeeded",
        artifacts: {
          "auto_rebase_result" => {
            "reason" => "rebased",
            "changed" => false,
            "post_sha" => "abc",
            "base_sha" => "old-base"
          }
        }
      )

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
    end

    def rebase_workflow(state, finished_at: nil)
      workflow = Workflows::Rebase.instantiate(job: job)
      workflow.steps.find_by!(kind: "agent_rebase").update!(state: "failed") if state == "failed"
      workflow.update!(state: state, finished_at: finished_at)
      workflow
    end

    context "rebase attempt cap (consecutive failures since last success)" do
      it "does not block a Job whose rebase workflows all succeeded" do
        stub_pr(pr_resource(mergeable: false))
        5.times { rebase_workflow("succeeded") }
        expect {
          described_class.perform_now(job.id)
        }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
      end

      it "does not block when only 1 failure follows prior successes" do
        stub_pr(pr_resource(mergeable: false))
        4.times { rebase_workflow("succeeded") }
        rebase_workflow("failed", finished_at: 61.minutes.ago)
        expect {
          described_class.perform_now(job.id)
        }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
      end

      it "blocks while the repeat-failure cooldown is active" do
        stub_pr(pr_resource(mergeable: false))
        PollRebaseJob::REBASE_ATTEMPT_CAP.times { rebase_workflow("failed") }
        expect {
          described_class.perform_now(job.id)
        }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
      end

      it "blocks when capped consecutive failures follow prior successes" do
        stub_pr(pr_resource(mergeable: false))
        4.times { rebase_workflow("succeeded") }
        PollRebaseJob::REBASE_ATTEMPT_CAP.times { rebase_workflow("failed") }
        expect {
          described_class.perform_now(job.id)
        }.not_to change { job.workflows.where(trigger_kind: "rebase").count }
      end

      it "ignores old rebase failures that do not match the current PR head/base" do
        stub_pr(pr_resource(mergeable: false, head_sha: "new-head", base_sha: "new-base"))
        PollRebaseJob::REBASE_ATTEMPT_CAP.times do
          rebase_workflow("failed").set_artifact!(
            "auto_rebase_result",
            {
              "reason" => "conflicted",
              "pre_sha" => "old-head",
              "base_sha" => "old-base"
            }
          )
        end

        expect {
          described_class.perform_now(job.id)
        }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
      end

      it "redispatches after capped failures once the cooldown expires" do
        stub_pr(pr_resource(mergeable: false))
        PollRebaseJob::REBASE_ATTEMPT_CAP.times do
          rebase_workflow("failed").update!(finished_at: 61.minutes.ago, updated_at: 61.minutes.ago)
        end

        expect {
          described_class.perform_now(job.id)
        }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
      end
    end

    it "uses external_pr_number when pr_number is nil" do
      job.update!(pr_number: nil, external_pr_number: 99)
      pr = pr_resource(mergeable: false)
      expect_any_instance_of(GithubClient).to receive(:pull_request)
        .with("acme/widgets", 99, hash_including(bypass_cache: false))
        .and_return(pr)

      expect {
        described_class.perform_now(job.id)
      }.to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)

      expect(job.workflows.where(trigger_kind: "rebase").last.work_unit).to have_attributes(
        state: "blocked",
        blocked_reason: WorkUnits::Gates::PatientRebase::REASON
      )
    end

    it "passes bypass_cache through when called with bypass_cache: true" do
      pr = pr_resource(mergeable: false)
      expect_any_instance_of(GithubClient).to receive(:pull_request)
        .with("acme/widgets", job.pr_number, hash_including(bypass_cache: true))
        .and_return(pr)

      described_class.perform_now(job.id, bypass_cache: true)
    end

    it "skips silently when neither pr_number nor external_pr_number is set" do
      job.update!(pr_number: nil, external_pr_number: nil)
      expect_any_instance_of(GithubClient).not_to receive(:pull_request)
      expect { described_class.perform_now(job.id) }.not_to change(Run, :count)
    end
  end

  describe ".enqueue_manual_check" do
    it "does not raise when enqueuing with bypass_cache: true (regression: concurrency key lambda arity)" do
      expect { described_class.enqueue_manual_check(job.id) }.not_to raise_error
    end

    it "enqueues PollRebaseJob with bypass_cache: true" do
      expect { described_class.enqueue_manual_check(job.id) }
        .to have_enqueued_job(described_class).with(job.id, bypass_cache: true)
    end
  end

  describe "concurrency key" do
    it "computes a stable per-job key when enqueued with only job_id (autonomous poller path)" do
      instance = described_class.new(job.id)
      expect(instance.concurrency_key).to include("rebase_poll:#{job.id}")
    end

    it "computes the same per-job key when enqueued with bypass_cache: true (manual check path)" do
      # Regression: the concurrency key lambda used to be a strict single-arg
      # lambda, which raised ArgumentError when Solid Queue invoked it with
      # the extra bypass_cache keyword argument added by enqueue_manual_check.
      instance = described_class.new(job.id, bypass_cache: true)
      expect { instance.concurrency_key }.not_to raise_error
      expect(instance.concurrency_key).to eq(described_class.new(job.id).concurrency_key)
    end
  end

  describe "per-repo concurrent-rebase cap" do
    # Defends the schema.rb-conflict scenario: many PRs become
    # unmergeable in the same poll cycle, autopoll mustn't fan out
    # one rebase workflow per Job in lockstep.
    it "skips when CONCURRENT_REBASES_PER_REPO active rebases exist on the same repo" do
      stub_pr(pr_resource(mergeable: false))

      PollRebaseJob::CONCURRENT_REBASES_PER_REPO.times do |i|
        sibling = Factories.job_with_run(user: user, repository: repository, issue_number: 100 + i, pr_number: 200 + i)
        workflow = Workflows::Rebase.instantiate(job: sibling)
        attach_work_unit(workflow, state: "queued")
        workflow.first_step.runs.create!(job: sibling, trigger_kind: "rebase", agent_provider: sibling.agent_provider)
      end

      expect { described_class.perform_now(job.id) }
        .not_to change { job.workflows.where(trigger_kind: "rebase").count }
    end

    it "fires when cross-repo active rebases don't reach the per-repo cap" do
      stub_pr(pr_resource(mergeable: false))

      # Same number of active rebases, but on a DIFFERENT repo —
      # shouldn't gate this Job's rebase.
      other_repo = Factories.repository(user: user, owner: "acme", name: "other-thing", default_branch: "main")
      PollRebaseJob::CONCURRENT_REBASES_PER_REPO.times do |i|
        sibling = Factories.job(user: user, repository: other_repo, issue_number: 200 + i, pr_number: 300 + i)
        workflow = Workflows::Rebase.instantiate(job: sibling)
        workflow.first_step.runs.create!(job: sibling, trigger_kind: "rebase", agent_provider: sibling.agent_provider)
      end

      expect { described_class.perform_now(job.id) }
        .to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
    end

    it "ignores already-terminal rebases in the count" do
      stub_pr(pr_resource(mergeable: false))

      # Many succeeded/failed rebases — shouldn't gate.
      10.times do |i|
        sibling = Factories.job(user: user, repository: repository, issue_number: 300 + i, pr_number: 400 + i)
        Workflow.create!(job: sibling, trigger_kind: "rebase", state: %w[ succeeded failed cancelled ].sample,
                         started_at: 1.hour.ago, finished_at: 30.minutes.ago)
      end

      expect { described_class.perform_now(job.id) }
        .to change { job.workflows.where(trigger_kind: "rebase").count }.by(1)
    end
  end
end
