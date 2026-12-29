require "rails_helper"

RSpec.describe MergeTrainFailureHandler, :ci_only do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:epic) { Factories.epic(user: user, repository: repository) }

  def member_job(issue_number:, state: "landing")
    Factories.job_record(
      user: user, repository: repository, epic: epic,
      issue_number: issue_number, state: state,
      pr_number: 500 + issue_number, branch_name: "syrus/issue-#{issue_number}"
    ).tap do |job|
      job.runs.create!(trigger_kind: "initial", agent_provider: job.agent_provider, head_sha: "member-head-#{issue_number}")
    end
  end

  def build_train(members)
    train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master",
                                integration_branch: "syrus/merge-train-epic-#{epic.id}-x")
    members.each_with_index { |job, i| MergeTrainMember.create!(merge_train: train, job: job, position: i) }
    train
  end

  # `failed` is the state the handler always sees in production: it runs from
  # Workflows::MergeTrain.after_fail, inside the transition to failed. The
  # preservation path reads it -- a preserved train is relaunched by resuming
  # this very workflow, which is only possible while it is failed with its
  # workspace intact.
  def build_workflow(train, owner_job, failure_reason: nil, state: "failed")
    Workflow.create!(job: owner_job, trigger_kind: "merge_train", state: state,
                      artifacts: { "merge_train_id" => train.id },
                      failure_reason: failure_reason)
  end

  def record_retryable_failure!(workflow, job, classification: "worker_died")
    step = Step.create!(workflow: workflow, kind: "merge_train_build", state: "failed", position: 1)
    run = Run.create!(job: job, step: step, trigger_kind: "merge_train", state: "failed")
    RunFailureClassification.create!(
      run: run, classification: classification, retryable: true, confidence: 0.95,
      reason: "The failure can be retried automatically.",
      classified_at: Time.current
    )
    run
  end

  # A non-retryable failure in a named step, which is how almost every real
  # merge-train failure arrives: grader_failure and application_error are both
  # retryable: false.
  def record_non_retryable_failure!(workflow, job, step_kind:, classification: "application_error")
    step = Step.create!(workflow: workflow, kind: step_kind, state: "failed", position: 1)
    run = Run.create!(job: job, step: step, trigger_kind: "merge_train", state: "failed")
    RunFailureClassification.create!(
      run: run, classification: classification, retryable: false, confidence: 0.9,
      reason: "Operator review is required.", classified_at: Time.current
    )
    run
  end

  # An unplaceable run: the step asked for a capability no live worker
  # advertises, so the member's code never executed. RunFailureClassifier files
  # this under the generic `application_error` fallback with retryable: false,
  # which is why the outcome -- not the classification -- is the discriminator.
  def record_unplaceable_failure!(workflow, job, step_kind:)
    step = Step.create!(workflow: workflow, kind: step_kind, state: "failed", position: 1)
    run = Run.create!(
      job: job, step: step, trigger_kind: "merge_train", state: "failed",
      agent_outcome: "no_capable_worker"
    )
    RunFailureClassification.create!(
      run: run, classification: "application_error", retryable: false, confidence: 0.4,
      reason: "The run failed with an unclassified application error.",
      classified_at: Time.current
    )
    run
  end

  def create_auto_retry_attempt!(workflow:, run:, classification:, attempt_number:, retry_kind: "retry_workflow")
    AutoRetryAttempt.create!(
      job: run.job,
      workflow: workflow,
      run: run,
      agent_provider: run.agent_provider,
      failure_classification: classification,
      retry_kind: retry_kind,
      attempt_number: attempt_number,
      scheduled_at: Time.current
    )
  end

  def stub_merge_train_failure_ladder(rungs)
    content = "merge_train:\n  failure_policy:\n#{rungs.map { |rung| "    - #{rung}" }.join("\n")}\n"
    stub_repository_content(repository, files: { SyrusYml::CONFIG_FILE => content })
  end

  describe "#call" do
    around do |example|
      previous = described_class.multisect_evaluator
      described_class.multisect_evaluator = nil
      example.run
    ensure
      described_class.multisect_evaluator = previous
    end

    # merge_train_build publishes the integration branch so the rest of the
    # chain is worker-independent. The landing path already deletes it on the
    # way out; a train that never lands has to as well, or every failed train
    # leaves a branch on the repository forever.
    it "deletes the published integration branch when the train does not land" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a, failure_reason: "merge_train: some genuine failure")
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).and_return(client)
      allow(client).to receive(:delete_branch).and_return(true)

      described_class.call(workflow: workflow)

      expect(client).to have_received(:delete_branch).with(repository.slug, train.integration_branch)
    end

    # Regression: the dispatcher fails a train it cannot place before any
    # step runs ("no live worker can run merge_train_assemble"), declaring the
    # no_capable_worker landing failure code. The train had no failed run, so
    # the handler fell back to attributable_failure and demoted every member to
    # implemented, dropping the operator's approvals for a worker outage.
    it "keeps every member approved when the train failed on a declared capability hold" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      reason = "no_capable_worker: no live worker can run merge_train_assemble (requires {\"os\":[\"linux\"]})"
      workflow = build_workflow(train, b, failure_reason: reason)
      workflow.set_artifact!(Workflows::AutoMerge::LANDING_FAILURE_CODE_ARTIFACT, LandingFailureCode::NO_CAPABLE_WORKER)
      allow(GithubClient).to receive(:for).and_return(instance_double(GithubClient, delete_branch: true))

      described_class.call(workflow: workflow)

      expect([ a.reload.state, b.reload.state ]).to eq(%w[approved approved])
      expect([ a.landing_failure_code, b.landing_failure_code ]).to all(eq(LandingFailureCode::NO_CAPABLE_WORKER))
      expect(train.reload.failure_code).to eq(LandingFailureCode::NO_CAPABLE_WORKER)
    end

    # Regression (found by the simulator fuzzer): a member's PR merged by
    # hand mid-train closes its Job, and the reconciler cancels the train for
    # it. The other members went through fail_landing and lost their approval
    # although nothing about their work was judged.
    it "keeps the other members' approval when the train is cancelled because a member's Job closed" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      workflow = build_workflow(train, b, state: "cancelled")
      b.update_columns(state: "closed", closure_reason: "pr_merged")
      workflow.set_artifact!("cancelled_reason", "job_closed")
      allow(GithubClient).to receive(:for).and_return(instance_double(GithubClient, delete_branch: true))

      described_class.call(workflow: workflow, cancelled: true)

      expect(a.reload.state).to eq("approved")
      expect(a.landing_failure_code).to eq(LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED)
      expect(b.reload.state).to eq("closed")
    end

    it "still fails the members' landing when the train is cancelled for any other reason" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a, state: "cancelled", failure_reason: "merge_train: some genuine failure")
      allow(GithubClient).to receive(:for).and_return(instance_double(GithubClient, delete_branch: true))

      described_class.call(workflow: workflow, cancelled: true)

      expect(a.reload.state).to eq("implemented")
    end

    it "still reverts members when the branch cannot be deleted" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a, failure_reason: "merge_train: some genuine failure")
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).and_return(client)
      allow(client).to receive(:delete_branch).and_raise(Octokit::Error.new)

      described_class.call(workflow: workflow)

      expect(a.reload.state).to eq("implemented")
      expect(train.reload.state).to eq("failed")
    end

    # A worker that dies takes CaptureRunDiagnostic with it, so every reason
    # fallback came back empty and the train was recorded as the bare string
    # "merge_train failed" -- twelve of them, unclassifiable after the fact.
    # RunFailureClassifier reaches the same verdict from the outside.
    it "names the failure classification when the run left no diagnostic" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      step = Step.create!(workflow: workflow, kind: "merge_train_build", state: "failed", position: 1)
      run = Run.create!(job: a, step: step, trigger_kind: "merge_train", state: "failed")
      RunFailureClassification.create!(
        run: run, classification: "worker_died", retryable: true, confidence: 0.95,
        reason: "The worker or agent process disappeared while the run was active.",
        classified_at: Time.current
      )

      described_class.call(workflow: workflow)

      expect(train.reload.failure_reason).to include("worker_died")
      expect(train.failure_reason).not_to eq("merge_train failed")
    end

    # And because the reason now says worker_died, LandingFailureHandler's
    # transient patterns match it: the member keeps its approval instead of
    # costing an operator a re-approval for a dead process.
    it "lets a worker death defer rather than clear the member's approval" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      step = Step.create!(workflow: workflow, kind: "merge_train_build", state: "failed", position: 1)
      run = Run.create!(job: a, step: step, trigger_kind: "merge_train", state: "failed")
      RunFailureClassification.create!(
        run: run, classification: "worker_died", retryable: true, confidence: 0.95,
        reason: "The worker or agent process disappeared while the run was active.",
        classified_at: Time.current
      )

      described_class.call(workflow: workflow)

      expect(train.reload.failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
      # `approved`, not `implemented`: defer_landing keeps whatever approval
      # the Job had, where fail_landing would have cleared it.
      expect(a.reload).to be_approved
      expect(a.landing_failure_code).to eq(LandingFailureCode::TRANSIENT_BLOCKER)
    end

    it "lets a structured rate_limited classification defer rather than clear approval" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_retryable_failure!(workflow, a, classification: "rate_limited")

      described_class.call(workflow: workflow)

      expect(a.reload).to be_approved
    end

    it "does not defer on rate-limit prose alone" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a, failure_reason: "Octokit::TooManyRequests: GitHub API rate limit exceeded")

      described_class.call(workflow: workflow)

      expect(train.reload.failure_code).not_to eq(LandingFailureCode::TRANSIENT_BLOCKER)
      expect(a.reload).not_to be_approved
    end

    it "keeps the assembly and integration branch on a retryable failure when the policy says so" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_retryable_failure!(workflow, a)

      described_class.call(workflow: workflow)

      expect(train.reload).not_to be_terminal
      expect(train.members.first.reload.state).not_to eq("failed")
      expect(a.reload).to be_landing
    end

    # The gate used to be retryability alone. An assemble that lost the landing
    # lock is classified non-retryable and is nobody's code, so the train was
    # torn down and the identical members were reassembled and regraded -- tens
    # of minutes of the one landing lock, to reach the same place.
    it "keeps the assembly when a train-level step failed and nothing is retryable" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_non_retryable_failure!(workflow, a, step_kind: "merge_train_assemble")

      described_class.call(workflow: workflow)

      expect(train.reload).not_to be_terminal
      expect(a.reload).to be_landing
    end

    # Preservation used to be a decision and nothing more: the train stayed
    # active, its workflow stayed failed, and nothing anywhere asked it to
    # continue -- so the reconciler's stale-train reaper failed it two minutes
    # later for "no active Workflow or WorkUnit owns it", throwing away the
    # real reason and the assembly both.
    it "schedules the relaunch that keeps a preserved train moving" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_non_retryable_failure!(workflow, a, step_kind: "merge_train_assemble")

      described_class.call(workflow: workflow)

      attempt = workflow.auto_retry_attempts.sole
      expect(attempt.retry_kind).to eq(AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND)
      expect(attempt.scheduled_at).to be_within(5.seconds).of(
        Time.current + described_class::PRESERVED_RELAUNCH_DELAY
      )
      expect(train.reload).not_to be_terminal
    end

    # Regression: the handler runs from the workflow's after_fail hook, which
    # AASM calls before the failed state is applied. Gating on
    # retry_available? there refused every preservation, so the specs above --
    # which call the handler on an already-failed workflow -- passed while no
    # production train was ever preserved.
    it "preserves the train when the workflow fails through its lifecycle hook" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a, state: "running")
      record_non_retryable_failure!(workflow, a, step_kind: "merge_train_assemble")

      workflow.fail!

      expect(workflow.auto_retry_attempts.sole.retry_kind).to eq(AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND)
      expect(train.reload).not_to be_terminal
    end

    # Without the override the merge-train retry policy answers `rebuild_unit`
    # for assemble, reconcile and land, and the rebuild asks the dispatcher for
    # a replacement train -- which refuses while this one is still active. The
    # relaunch has to resume the preserved workflow instead.
    it "records a resume-in-place remediation on the step it preserved" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      run = record_non_retryable_failure!(workflow, a, step_kind: "merge_train_assemble")

      described_class.call(workflow: workflow)

      expect(run.step.reload.details["remediation"]).to eq("resume_step")
    end

    # The inverse of the promise: if the relaunch cannot be delivered, the
    # train must not be preserved. Leaving it active with nothing driving it is
    # the exact state preservation was supposed to prevent.
    it "tears the train down when the preserved workspace is already gone" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_non_retryable_failure!(workflow, a, step_kind: "merge_train_assemble")
      workflow.update_columns(cleaned_up_at: Time.current)

      described_class.call(workflow: workflow)

      expect(train.reload).to be_terminal
      expect(workflow.auto_retry_attempts).to be_empty
      logged = JobLog.where(run_id: Run.where(job_id: a.id).select(:id)).map(&:chunk).join("\n")
      expect(logged).to include("not preserving the train")
    end

    it "tears the train down when there is no failed step left to resume" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      run = record_non_retryable_failure!(workflow, a, step_kind: "merge_train_assemble")
      run.step.update_columns(state: "succeeded")

      described_class.call(workflow: workflow)

      expect(train.reload).to be_terminal
      expect(workflow.auto_retry_attempts).to be_empty
    end

    # `allow_preservation: false` is how the relaunch reports back that it could
    # not start: the train has to end on its real reason, not on the reaper's.
    it "never preserves when preservation is explicitly disallowed" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a, failure_reason: "merge_train: assemble lost the landing lock")
      record_non_retryable_failure!(workflow, a, step_kind: "merge_train_assemble")

      described_class.call(workflow: workflow, allow_preservation: false)

      expect(train.reload).to be_terminal
      expect(train.reload.failure_reason).to include("assemble lost the landing lock")
      expect(workflow.auto_retry_attempts).to be_empty
    end

    # Regression: teardown follows only a preservation decision, yet members
    # went through fail_landing and lost their approval -- eight Jobs needed
    # manual re-approval after one train's relaunch was refused.
    it "returns every member to the queue with its approval when a preserved train is torn down" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      workflow = build_workflow(train, b, failure_reason: "merge_train: refusing to land abc: validation evidence is for def")
      record_non_retryable_failure!(workflow, b, step_kind: "merge_train_land", classification: "unclassified")
      allow_any_instance_of(described_class).to receive(:delete_integration_branch)

      described_class.call(workflow: workflow, allow_preservation: false)

      expect(train.reload).to be_terminal
      expect([ a.reload, b.reload ]).to all(be_approved)
      expect(a.landing_failure_code).to eq(LandingFailureCode::MERGE_TRAIN_REBUILD_REQUIRED)
    end

    # The conservative half of the same gate: a member that broke the build
    # must still fail out, or the train wedges on that defect forever.
    it "tears the assembly down when a member-attributable step failed" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_non_retryable_failure!(workflow, a, step_kind: "merge_train_build")

      described_class.call(workflow: workflow)

      expect(train.reload).to be_terminal
    end

    # The whole reason this exists. `no_capable_worker` reached a grader -- a
    # step kind deliberately attributed to the member -- and tore down 14 sound
    # assemblies in one day, each costing 45-167 minutes of the landing lock,
    # for a capability no worker in the fleet advertised.
    it "preserves the assembly when a grader could not be placed on any worker" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_unplaceable_failure!(workflow, a, step_kind: "grader")

      described_class.call(workflow: workflow)

      expect(train.reload).not_to be_terminal
    end

    it "preserves the assembly for an unplaceable run in any step, not just a grader" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_unplaceable_failure!(workflow, a, step_kind: "merge_train_build")

      described_class.call(workflow: workflow)

      expect(train.reload).not_to be_terminal
    end

    it "still tears the assembly down for a grader failure, which a member can cause" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_non_retryable_failure!(workflow, a, step_kind: "grader", classification: "grader_failure")

      described_class.call(workflow: workflow)

      expect(train.reload).to be_terminal
    end

    it "does not rerun a preserved landing fix on an assembly missing its required revision" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      member = member_job(issue_number: 1)
      train = build_train([ member ])
      workflow = build_workflow(train, member)
      record_non_retryable_failure!(workflow, member, step_kind: "landing_fix", classification: "required_commit_unavailable")
      allow_any_instance_of(described_class).to receive(:delete_integration_branch)

      expect { described_class.call(workflow:) }.not_to change(AutoRetryAttempt, :count)
      expect(train.reload).to be_terminal
    end

    it "stops preserving a landing fix when its provider-independent circuit is spent" do
      member = member_job(issue_number: 1)
      train = build_train([ member ])
      workflow = build_workflow(train, member)
      run = record_non_retryable_failure!(workflow, member, step_kind: "landing_fix", classification: "provider_auth_expired")
      create_auto_retry_attempt!(workflow:, run:, classification: "provider_auth_expired",
        attempt_number: 1, retry_kind: "preserved_merge_train").update!(performed_at: Time.current)
      run.update_columns(agent_provider: "codex")
      allow_any_instance_of(described_class).to receive(:delete_integration_branch)

      expect { described_class.call(workflow:) }.not_to change(AutoRetryAttempt, :count)
      expect(train.reload).to be_terminal
      expect(run.step.reload.details.to_h).not_to have_key("remediation")
    end

    it "records the rung it resolved and why, so the ladder can be tuned on evidence" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_non_retryable_failure!(workflow, a, step_kind: "merge_train_assemble")

      described_class.call(workflow: workflow)

      logged = JobLog.where(run_id: Run.where(job_id: a.id).select(:id)).map(&:chunk).join("\n")
      expect(logged).to include("failure rung")
      expect(logged).to include("merge_train_assemble")
      expect(logged).to include("preservable=true")
    end

    it "lets the repository .syrus.yml ladder override the instance default" do
      AppSetting.current.update!(merge_train_failure_policy: "restart")
      stub_merge_train_failure_ladder([ "keep_assembly" ])
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_retryable_failure!(workflow, a)

      described_class.call(workflow: workflow)

      expect(train.reload).not_to be_terminal
      expect(a.reload).to be_landing
    end

    it "keeps using the instance default on later attempts when the repository has no ladder" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      run = record_retryable_failure!(workflow, a)
      create_auto_retry_attempt!(workflow: workflow, run: run, classification: "worker_died", attempt_number: 1)

      described_class.call(workflow: workflow)

      expect(train.reload).not_to be_terminal
      expect(a.reload).to be_landing
    end

    it "maps the retry attempt to the repository .syrus.yml ladder rung" do
      stub_merge_train_failure_ladder([ "restart", "keep_assembly" ])
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      run = record_retryable_failure!(workflow, a)
      create_auto_retry_attempt!(workflow: workflow, run: run, classification: "worker_died", attempt_number: 1)

      described_class.call(workflow: workflow)

      expect(train.reload).not_to be_terminal
      expect(a.reload).to be_landing
    end

    it "falls back to restart when the retry attempt is past the repository .syrus.yml ladder" do
      stub_merge_train_failure_ladder([ "keep_assembly" ])
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      run = record_retryable_failure!(workflow, a)
      create_auto_retry_attempt!(workflow: workflow, run: run, classification: "worker_died", attempt_number: 1)

      described_class.call(workflow: workflow)

      expect(train.reload).to be_terminal
      expect(train.members.first.reload.state).to eq("failed")
    end

    it "skips unknown repository .syrus.yml ladder rungs" do
      stub_merge_train_failure_ladder([ "future_rung", "keep_assembly" ])
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      record_retryable_failure!(workflow, a)

      described_class.call(workflow: workflow)

      expect(train.reload).not_to be_terminal
      expect(a.reload).to be_landing
    end

    it "stops the repository .syrus.yml ladder at the automatic retry budget" do
      stub_merge_train_failure_ladder([ "future_1", "future_2", "future_3", "keep_assembly" ])
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      run = record_retryable_failure!(workflow, a, classification: "rate_limited")
      AutoRetryAttempt::MAX_ATTEMPTS.times do |index|
        create_auto_retry_attempt!(workflow: workflow, run: run, classification: "rate_limited", attempt_number: index + 1, retry_kind: "failed_step")
      end

      described_class.call(workflow: workflow)

      expect(train.reload).to be_terminal
      expect(train.members.first.reload.state).to eq("failed")
    end

    it "still tears the train down under keep_assembly when the failure is not retryable" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_assembly")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a)
      step = Step.create!(workflow: workflow, kind: "merge_train_build", state: "failed", position: 1)
      run = Run.create!(job: a, step: step, trigger_kind: "merge_train", state: "failed")
      RunFailureClassification.create!(
        run: run, classification: "grader_failure", retryable: false, confidence: 0.9,
        reason: "required graders failed", classified_at: Time.current
      )

      described_class.call(workflow: workflow)

      expect(train.reload).to be_terminal
      expect(train.members.first.reload.state).to eq("failed")
    end

    it "withdraws only the agent-attributed culprit and defers the other members for a rederived train" do
      culprit = member_job(issue_number: 1)
      other = member_job(issue_number: 2)
      culprit.update!(approved_at: 1.hour.ago, approved_via: "operator")
      other.update!(approved_at: 1.hour.ago, approved_via: "operator")
      train = build_train([ culprit, other ])
      workflow = build_workflow(train, culprit, failure_reason: "merge_train_agent withdrew #{culprit.slug}")
      workflow.set_artifact!(Steps::MergeTrainAgent::WITHDRAWN_JOB_ID_ARTIFACT, culprit.id)
      failed_step = Step.create!(workflow: workflow, kind: "merge_train_agent", state: "failed", position: 5)
      failed_run = Run.create!(job: culprit, step: failed_step, trigger_kind: "merge_train", state: "failed")
      RunDiagnostic.create!(
        run: failed_run,
        error_class: "Steps::Base::StepFailed",
        error_message: "merge_train_agent withdrew #{culprit.slug}",
        problem_code: "merge_train_rebuild_required"
      )

      described_class.call(workflow: workflow)

      expect(train.reload).to be_terminal
      expect(culprit.reload).to be_implemented
      expect(culprit.approved_at).to be_nil
      expect(other.reload).to be_approved
      expect(train.members.map(&:reload).map(&:state)).to all(eq("failed"))
    end

    it "starts the configured multisect rung as visible workflow steps" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      workflow = build_workflow(
        train,
        b,
        failure_reason: "required graders failed",
      )
      workflow.update!(artifacts: workflow.artifacts.merge(
        GraderLoopProgress::ARTIFACT_KEY => [
          { "iteration" => 1, "failing_set" => [ "spec/a_spec.rb\u0000fails" ] }
        ]
      ))
      failed_step = Step.create!(workflow: workflow, kind: "merge_train_build", state: "failed", position: 1)
      Run.create!(job: b, step: failed_step, trigger_kind: "merge_train", state: "failed")
      workflow.update_columns(state: "failed")
      config = SyrusYml::Config.new(
        prepare: nil, grade: nil, hooks: nil, adversarial_review: nil, review_notes: nil, agent_insight: nil,
        formatters: [], generated: [], deployment_stages: [], preview: nil, deploy: nil,
        delivery: nil, raw_delivery: nil, approval: nil, external_prs: nil,
        merge_train: SyrusYml::MergeTrainConfig.new(failure_policy: nil, failure_rungs: [ "multisect" ]),
        project: nil, targets: [], target_graph: nil, scripts: {}, visual_review: nil
      )
      allow(RepoDefaultBranchSyrusYml).to receive(:for_job).with(b).and_return(
        RepoDefaultBranchSyrusYml::Result.new(config: config, source: ".syrus.yml", note: nil, outcome: :loaded)
      )
      described_class.multisect_evaluator = ->(**) { raise "multisect should run through workflow steps" }
      AppSetting.current.update!(merge_train_multisect_section_width: 2)

      described_class.call(workflow: workflow)

      workflow.reload
      expect(workflow).to be_running
      expect(workflow.steps.order(:position).pluck(:kind)).to include(
        "merge_train_multisect_prepare",
        "merge_train_multisect_collect"
      )
      expect(workflow.artifact(Steps::MergeTrainMultisectStep::STARTED_ARTIFACT_KEY)).to be_present
      expect(workflow.artifact(MergeTrainMultisect::ARTIFACT_KEY)).to be_nil
      expect(train.reload).not_to be_terminal
    end

    it "preserves members after multisect records an attributed member" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      workflow = build_workflow(train, b, failure_reason: "merge_train_multisect: attributed failure to #{a.slug}")
      failed_step = Step.create!(workflow: workflow, kind: "merge_train_multisect_collect", state: "failed", position: 1)
      Run.create!(job: b, step: failed_step, trigger_kind: "merge_train", state: "failed")
      workflow.update_columns(state: "failed")
      workflow.set_artifact!(Steps::MergeTrainMultisectStep::STARTED_ARTIFACT_KEY, Time.current.iso8601)
      workflow.set_artifact!(
        MergeTrainMultisect::ARTIFACT_KEY,
        {
          "status" => "attributed",
          "reason" => "isolated_member",
          "attributed_member" => MergeTrainMultisect.member_payload(train.members.find_by!(job: a))
        }
      )
      expect(LandingFailureHandler).not_to receive(:call)
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).and_return(client)
      expect(client).not_to receive(:delete_branch)

      described_class.call(workflow: workflow)

      expect(train.reload).not_to be_terminal
      expect(train.members.reload.map(&:state)).not_to include("failed")
      expect(a.reload).to be_landing
      expect(b.reload).to be_landing
    end

    it "tries the cheaper keep_assembly rung before keep_fixes on a retryable non-stale failure" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_fixes")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_sha: "oldint123")
      workflow = build_workflow(train, a)
      step = Step.create!(workflow: workflow, kind: "merge_train_build", state: "failed", position: 1)
      run = Run.create!(job: a, step: step, trigger_kind: "merge_train", state: "failed")
      RunFailureClassification.create!(
        run: run, classification: "worker_died", retryable: true, confidence: 0.95,
        reason: "The worker or agent process disappeared while the run was active.",
        classified_at: Time.current
      )
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).and_return(client)
      allow(client).to receive(:delete_branch)

      described_class.call(workflow: workflow)

      expect(client).not_to have_received(:delete_branch)
      expect(train.reload).not_to be_terminal
      expect(train.members.first.reload.state).not_to eq("failed")
      expect(a.reload).to be_landing
    end

    it "keeps the old integration branch available for keep_fixes after a stale-base failure" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_fixes")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_sha: "oldint123")
      workflow = build_workflow(
        train,
        a,
        failure_reason: "merge_train: base moved from oldbase to newbase; rebuild required"
      )
      workflow.set_artifact!("merge_train_base_sha", "oldbase")
      stale_step = Step.create!(workflow: workflow, kind: "merge_train_land", state: "failed", position: 0)
      stale_run = Run.create!(job: a, step: stale_step, trigger_kind: "merge_train", state: "failed")
      RunDiagnostic.create!(run: stale_run, error_class: "Steps::Base::StepFailed", error_message: "stale",
                            problem_code: "merge_train_rebuild_required")
      repair = Step.create!(workflow: workflow, kind: "landing_fix", state: "succeeded", position: 1)
      Run.create!(job: a, step: repair, trigger_kind: "merge_train", state: "succeeded",
        base_sha: "oldint122", head_sha: "oldint123")
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).and_return(client)
      allow(client).to receive(:delete_branch)

      described_class.call(workflow: workflow)

      expect(client).not_to have_received(:delete_branch)
      expect(a.reload.state).to eq("approved")
      expect(train.reload.state).to eq("failed")
    end

    it "does not keep fixes for a non-retryable failure" do
      AppSetting.current.update!(merge_train_failure_policy: "keep_fixes")
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      train.update!(integration_sha: "oldint123")
      workflow = build_workflow(train, a)
      step = Step.create!(workflow: workflow, kind: "merge_train_build", state: "failed", position: 1)
      run = Run.create!(job: a, step: step, trigger_kind: "merge_train", state: "failed")
      RunFailureClassification.create!(
        run: run, classification: "grader_failure", retryable: false, confidence: 0.9,
        reason: "required graders failed", classified_at: Time.current
      )
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).and_return(client)
      allow(client).to receive(:delete_branch).and_return(true)

      described_class.call(workflow: workflow)

      expect(client).to have_received(:delete_branch).with(repository.slug, train.integration_branch)
      expect(train.reload).to be_terminal
      expect(train.members.first.reload.state).to eq("failed")
    end

    it "keeps verified landing fixes after non-retryable grader exhaustion when the repository rung says keep_fixes" do
      AppSetting.current.update!(merge_train_failure_policy: "restart")
      a = member_job(issue_number: 1)
      stub_repository_content(a.repository, files: {
        SyrusYml::CONFIG_FILE => "merge_train:\n  failure_policy:\n    - keep_fixes\n    - keep_assembly\n    - restart\n"
      })
      train = build_train([ a ])
      train.update!(integration_sha: "repair123")
      workflow = build_workflow(train, a, failure_reason: "loop_exhausted_after_grader_failure")
      workflow.set_artifact!("merge_train_base_sha", "base123")
      repair = Step.create!(workflow: workflow, kind: "landing_fix", state: "succeeded", position: 1)
      Run.create!(job: a, step: repair, trigger_kind: "merge_train", state: "succeeded",
        base_sha: "member123", head_sha: "repair123")
      grader = Step.create!(workflow: workflow, kind: "grader_collect", state: "failed", position: 2)
      failed_run = Run.create!(job: a, step: grader, trigger_kind: "merge_train", state: "failed",
        agent_outcome: "grader_failure")
      RunFailureClassification.create!(run: failed_run, classification: "grader_failure", retryable: false,
        classified_at: Time.current)
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).and_return(client)
      allow(client).to receive(:delete_branch).and_return(true)

      described_class.call(workflow: workflow)

      expect(client).not_to have_received(:delete_branch)
      expect(train.reload.state).to eq("failed")
    end

    it "reverts members with no evidence of landing back to a re-landable state" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a, failure_reason: "merge_train: some genuine failure")

      described_class.call(workflow: workflow)

      expect(train.reload.state).to eq("failed")
      expect(a.reload.state).to eq("implemented")
      expect(train.members.find_by(job: a).state).to eq("failed")
    end

    it "does not pull a member out of landing when replacement work already owns it" do
      a = member_job(issue_number: 1)
      old_train = build_train([ a ])
      old_workflow = build_workflow(old_train, a, failure_reason: "merge_train: stale attempt failed")

      replacement_train = build_train([ a ])
      replacement_workflow = WorkUnits::Launcher.instantiate(
        kind: "merge_train",
        job: a,
        artifacts: { "merge_train_id" => replacement_train.id }
      )
      replacement_workflow.update!(state: "running", started_at: Time.current)
      replacement_workflow.work_unit.update!(state: "running", started_at: Time.current)

      described_class.call(workflow: old_workflow)

      expect(a.reload).to be_landing
      expect(old_train.members.find_by(job: a).reload.state).to eq("failed")
      expect(replacement_workflow.work_unit.reload).to be_running
    end

    # Regression for a production incident: a land step that crashes AFTER
    # GitHub genuinely merged the integration branch (e.g. between
    # record_integration_merge_commit! and reconcile_members! finishing for
    # every member) must not blanket-revert members whose commits are
    # already safely on base -- that would force them through re-approval
    # (or worse, a future re-land) for work that already landed.
    it "does not revert a member whose commits already landed via a real integration merge before the crash" do
      a = member_job(issue_number: 1)
      b = member_job(issue_number: 2)
      train = build_train([ a, b ])
      workflow = build_workflow(train, b, failure_reason: "merge_train: reconcile_members! crashed")
      LandedCommit.create!(landable: epic, sha: "trainsha789", kind: "integration_merge", position: 0)
      LandedCommit.create!(landable: a, sha: "a-landed-1", kind: "implementation", position: 0)
      # `b` never got its build-time commits recorded for this attempt --
      # genuinely not landed, and must still be reverted.
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).and_return(client)
      allow(client).to receive(:delete_branch).and_return(true)
      allow(client).to receive(:add_issue_comment)
      allow(client).to receive(:close_pull_request)
      allow(client).to receive(:fetch_issue).and_return(OpenStruct.new(state: "open"))
      allow(client).to receive(:close_issue)

      described_class.call(workflow: workflow)

      expect(a.reload).to be_closed
      expect(a.closure_reason).to eq("pr_merged")
      expect(a.landed_sha).to eq("trainsha789")
      expect(train.members.find_by(job: a).state).to eq("merged")

      expect(b.reload.state).to eq("implemented")
      expect(train.members.find_by(job: b).state).to eq("failed")
      expect(train.reload.state).to eq("failed")
    end

    # The gap this closes: a self-healed member never goes through
    # Steps::MergeTrainLand's integration-PR merge (there is no integration
    # PR here -- the member's commits reached base through an earlier build
    # that this workflow never saw finish), so nothing else ever comments on
    # or closes its GitHub PR. Left alone, that PR stays open on GitHub
    # forever even though the Job itself closes pr_merged.
    it "comments on and closes a self-healed member's GitHub PR, not just the Job record" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a, failure_reason: "merge_train: reconcile_members! crashed")
      LandedCommit.create!(landable: epic, sha: "trainsha321", kind: "integration_merge", position: 0)
      LandedCommit.create!(landable: a, sha: "a-landed-1", kind: "implementation", position: 0)
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).and_return(client)
      allow(client).to receive(:delete_branch).and_return(true)
      allow(client).to receive(:add_issue_comment)
      allow(client).to receive(:close_pull_request)
      allow(client).to receive(:fetch_issue).and_return(OpenStruct.new(state: "open"))
      allow(client).to receive(:close_issue)

      described_class.call(workflow: workflow)

      expect(client).to have_received(:add_issue_comment)
        .with(repository.slug, a.pr_number, a_string_including("Landed via", a.slug))
      expect(client).to have_received(:close_pull_request).with(repository.slug, a.pr_number)
      expect(client).to have_received(:close_issue).with(repository.slug, a.issue_number)
      expect(a.reload).to be_closed
      expect(a.closure_reason).to eq("pr_merged")
    end

    # Regression (formal/SyrusModel/MemberLandingCleanup.lean): every path that
    # lands a train member cleans up the same way. The land step and the
    # reconciler's member repair retarget stacked child PRs onto the base and
    # delete the member branch; a self-healed member's child PRs kept pointing
    # at its landed branch.
    it "retargets stacked children and deletes a self-healed member's branch" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a, failure_reason: "merge_train: reconcile_members! crashed")
      LandedCommit.create!(landable: epic, sha: "trainsha987", kind: "integration_merge", position: 0)
      LandedCommit.create!(landable: a, sha: "a-landed-1", kind: "implementation", position: 0)
      client = instance_double(GithubClient, add_issue_comment: true, close_pull_request: true)
      allow(GithubClient).to receive(:for).and_return(client)
      allow(client).to receive(:delete_branch).and_return(true)
      allow(client).to receive(:fetch_issue).and_return(OpenStruct.new(state: "closed"))
      allow(StackChildPullRequestRetargeter).to receive(:call)

      described_class.call(workflow: workflow)

      expect(StackChildPullRequestRetargeter).to have_received(:call)
        .with(hash_including(client: client, parent: a, base: train.base_branch))
      expect(client).to have_received(:delete_branch).with(repository.slug, "syrus/issue-1")
      expect(a.reload.branch_deleted_at).to be_present
    end

    # PR cleanup is best-effort -- a GitHub hiccup while commenting/closing
    # must not stop the Job from correctly closing pr_merged, the same way
    # delete_integration_branch's failures don't stop member reverting.
    it "still closes the Job pr_merged when GitHub PR reconciliation fails" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      workflow = build_workflow(train, a, failure_reason: "merge_train: reconcile_members! crashed")
      LandedCommit.create!(landable: epic, sha: "trainsha654", kind: "integration_merge", position: 0)
      LandedCommit.create!(landable: a, sha: "a-landed-1", kind: "implementation", position: 0)
      client = instance_double(GithubClient)
      allow(GithubClient).to receive(:for).and_return(client)
      allow(client).to receive(:delete_branch).and_return(true)
      allow(client).to receive(:add_issue_comment).and_raise(Octokit::Error.new)
      allow(client).to receive(:close_pull_request)
      allow(client).to receive(:fetch_issue).and_return(OpenStruct.new(state: "closed"))

      expect { described_class.call(workflow: workflow) }.not_to raise_error

      expect(a.reload).to be_closed
      expect(a.closure_reason).to eq("pr_merged")
    end

    it "scopes landed-commit evidence to the failing attempt, ignoring stale rows from an earlier attempt" do
      a = member_job(issue_number: 1)
      train = build_train([ a ])
      # A much earlier (unrelated) attempt's LandedCommit for the same Job --
      # must not count as evidence that THIS attempt's train landed it.
      LandedCommit.create!(landable: a, sha: "stale-old-commit", kind: "implementation", position: 0,
                            created_at: 1.day.ago, updated_at: 1.day.ago)
      workflow = build_workflow(train, a, failure_reason: "merge_train: build crashed")
      LandedCommit.create!(landable: epic, sha: "trainsha999", kind: "integration_merge", position: 0)

      described_class.call(workflow: workflow)

      expect(a.reload).not_to be_closed
      expect(a.state).to eq("implemented")
    end

    it "does not touch a member already marked merged" do
      a = member_job(issue_number: 1, state: "closed")
      owner = member_job(issue_number: 2)
      train = build_train([ a ])
      train.members.find_by(job: a).update!(state: "merged")
      workflow = build_workflow(train, owner, failure_reason: "merge_train: unrelated later failure")

      expect { described_class.call(workflow: workflow) }.not_to raise_error

      expect(train.members.find_by(job: a).state).to eq("merged")
    end
  end
end
