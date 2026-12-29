require "rails_helper"

RSpec.describe PollMainBranchHealthJob do
  include ActiveJob::TestHelper
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, main_branch_health_enabled: true) }
  let(:sha) { "abc123def456" }

  before do
    allow_any_instance_of(GithubClient).to receive(:repository_default_branch).and_return(repository.default_branch)
  end

  def stub_sha(sha)
    allow_any_instance_of(GithubClient).to receive(:branch_head_sha).and_return(sha)
  end

  def stub_check_runs(summary)
    allow_any_instance_of(GithubClient).to receive(:main_branch_check_runs_summary_for).and_return(summary)
  end

  it "does not poll while a repository configuration issue holds the schedule" do
    RepositoryConfigIssue.open!(repository, kind: "invalid_configuration", evidence: { note: "bad yaml" })
    allow(Probes::RepositoryConfig).to receive(:call).and_return(Probes::Result.new(probe: :repository_config, status: :failed, code: :syrus_yml_invalid))

    expect_any_instance_of(GithubClient).not_to receive(:branch_head_sha)

    described_class.perform_now(repository.id)
  end

  it "polls again once the issue's probe passes and clears it" do
    RepositoryConfigIssue.open!(repository, kind: "invalid_configuration", evidence: { note: "bad yaml" })
    allow(Probes::RepositoryConfig).to receive(:call).and_return(Probes::Result.new(probe: :repository_config, status: :passed))
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    described_class.perform_now(repository.id)

    expect(RepositoryConfigIssue.open_issues.where(repository_id: repository.id)).to be_empty
    expect(repository.reload.last_health_checked_sha).to eq(sha)
  end

  it "delays autonomous polling while the persisted rate limit is exhausted" do
    user.update!(
      gh_rate_limit_remaining: 0,
      gh_rate_limit_reset_at: 30.minutes.from_now,
      gh_rate_limit_observed_at: Time.current
    )

    expect_any_instance_of(GithubClient).not_to receive(:branch_head_sha)

    expect {
      described_class.perform_now(repository.id)
    }.to have_enqueued_job(described_class).with(repository.id)
  end

  it "treats TooManyRequests as coordinated autonomous poll backoff" do
    allow_any_instance_of(GithubClient).to receive(:branch_head_sha).and_raise(Octokit::TooManyRequests.new)

    expect {
      described_class.perform_now(repository.id)
    }.to have_enqueued_job(described_class).with(repository.id)
  end

  it "sets ci_health to healthy when all checks pass" do
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    described_class.perform_now(repository.id)

    expect(repository.reload.ci_health).to eq("healthy")
    expect(repository.last_health_checked_sha).to eq(sha)
    expect(repository.last_ci_evaluated_sha).to eq(sha)
  end

  it "polls and records every configured delivery-track branch independently" do
    tracks = {
      "development" => Data.define(:branch).new("develop"),
      "release" => Data.define(:branch).new("main")
    }
    policy = instance_double(DeliveryPolicy, tracks: tracks)
    allow(DeliveryPolicy).to receive(:for).with(repository: repository).and_return(policy)
    allow_any_instance_of(GithubClient).to receive(:branch_head_sha) do |_client, _slug, branch|
      { "develop" => "develop-sha", "main" => "release-sha" }.fetch(branch)
    end
    allow_any_instance_of(GithubClient).to receive(:main_branch_check_runs_summary_for) do |_client, _slug, branch_sha|
      {
        any?: true, pending?: false,
        any_failed?: branch_sha == "develop-sha",
        all_passed?: branch_sha == "release-sha",
        any_cancelled?: false,
        failed_checks: branch_sha == "develop-sha" ? [ { "name" => "fast-tests" } ] : []
      }
    end

    described_class.perform_now(repository.id)

    expect(MainBranchHealth::HealthCheck.find_by!(repository: repository, branch: "develop", sha: "develop-sha").ci_health).to eq("broken")
    expect(MainBranchHealth::HealthCheck.find_by!(repository: repository, branch: "main", sha: "release-sha").ci_health).to eq("healthy")
  end

  it "keeps using an intentionally configured branch when it exists" do
    repository.update!(default_branch: "develop")
    expect_any_instance_of(GithubClient).to receive(:branch_head_sha).with(repository.slug, "develop").and_return(sha)
    expect_any_instance_of(GithubClient).not_to receive(:repository_default_branch)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    expect {
      described_class.perform_now(repository.id)
    }.to have_enqueued_job(MainGraderWorkflowJob).with(repository.id, sha)

    expect(repository.reload.default_branch).to eq("develop")
    expect(repository.ci_health).to eq("healthy")
  end

  it "falls back to GitHub's default branch for the poll when the configured branch no longer exists" do
    repository.update!(default_branch: "develop")
    not_found = Octokit::NotFound.new(status: 404, body: { message: "Not Found" })
    allow_any_instance_of(GithubClient).to receive(:branch_head_sha).with(repository.slug, "develop").and_raise(not_found)
    allow_any_instance_of(GithubClient).to receive(:repository_default_branch).with(repository.slug).and_return("main")
    allow_any_instance_of(GithubClient).to receive(:branch_head_sha).with(repository.slug, "main").and_return(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    expect {
      described_class.perform_now(repository.id)
    }.to have_enqueued_job(MainGraderWorkflowJob).with(repository.id, sha, base_branch: "main")

    expect(repository.reload.default_branch).to eq("develop")
    expect(repository.ci_health).to eq("healthy")
  end

  it "sets ci_health to broken when any check fails" do
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: true, all_passed?: false, any_cancelled?: false })

    described_class.perform_now(repository.id)

    expect(repository.reload.ci_health).to eq("broken")
    expect(repository.last_health_checked_sha).to eq(sha)
  end

  it "sets ci_health to inconclusive when all failures are cancellations" do
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, any_cancelled?: true, all_passed?: false })

    described_class.perform_now(repository.id)

    expect(repository.reload.ci_health).to eq("inconclusive")
    expect(repository.last_health_checked_sha).to eq(sha)
    expect(repository.last_ci_evaluated_sha).to eq(sha)
  end

  it "sets ci_health to inconclusive when some checks pass and some are cancelled" do
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, any_cancelled?: true, all_passed?: false })

    described_class.perform_now(repository.id)

    expect(repository.reload.ci_health).to eq("inconclusive")
  end

  it "does not mark CI broken when only cancelled checks exist" do
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, any_cancelled?: true, all_passed?: false })

    described_class.perform_now(repository.id)

    expect(repository.reload.main_health).not_to eq("broken")
  end

  it "marks ci_health unknown when checks are still pending on a new SHA" do
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: true, any_failed?: false, all_passed?: false })

    repository.update!(ci_health: "healthy")
    described_class.perform_now(repository.id)

    expect(repository.reload.ci_health).to eq("unknown")
    expect(repository.last_health_checked_sha).to eq(sha)
  end

  it "carries broken health forward to a new SHA while checks are pending" do
    repository.update!(
      last_health_checked_sha: "oldsha",
      ci_health: "broken",
      grader_health: "broken"
    )
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: true, any_failed?: false, all_passed?: false })

    described_class.perform_now(repository.id)

    repository.reload
    expect(repository.last_health_checked_sha).to eq(sha)
    expect(repository.ci_health).to eq("broken")
    expect(repository.grader_health).to eq("broken")
    expect(repository.main_health).to eq("broken")
  end

  it "marks ci_health not_configured when no checks exist" do
    stub_sha(sha)
    stub_check_runs({ any?: false, pending?: false, any_failed?: false, all_passed?: false })

    described_class.perform_now(repository.id)

    expect(repository.reload.ci_health).to eq("not_configured")
    expect(repository.last_health_checked_sha).to eq(sha)
  end

  it "re-reads a not_configured SHA and resets it when checks appear pending, then detects red" do
    stub_sha(sha)
    stub_check_runs({ any?: false, pending?: false, any_failed?: false, all_passed?: false })
    described_class.perform_now(repository.id)
    repository.update!(last_graded_sha: sha, grader_health: "healthy")
    expect(repository.reload.ci_health).to eq("not_configured")

    stub_check_runs({ any?: true, pending?: true, any_failed?: false, all_passed?: false })
    described_class.perform_now(repository.id)
    repository.reload
    expect(repository.ci_health).to eq("unknown")
    expect(repository.last_ci_evaluated_sha).to be_nil

    stub_check_runs({ any?: true, pending?: false, any_failed?: true, all_passed?: false, any_cancelled?: false, failed_checks: [] })
    described_class.perform_now(repository.id)
    expect(repository.reload.ci_health).to eq("broken")
  end

  it "skips the job early when SHA matches last checked, health is known, and SHA has been graded" do
    repository.update!(last_health_checked_sha: sha, last_graded_sha: sha, last_ci_evaluated_sha: sha, ci_health: "healthy", grader_health: "healthy")
    stub_sha(sha)

    expect_any_instance_of(GithubClient).not_to receive(:main_branch_check_runs_summary_for)
    described_class.perform_now(repository.id)
  end

  it "does not re-poll once CI is conclusively measured broken for the SHA" do
    # A genuinely broken SHA (measured, so last_ci_evaluated_sha == sha) should
    # not re-poll every tick — it waits for a replacement SHA. Guards against
    # row spam / redundant API calls.
    repository.update!(last_health_checked_sha: sha, last_graded_sha: sha, last_ci_evaluated_sha: sha, ci_health: "broken", grader_health: "healthy")
    stub_sha(sha)

    expect_any_instance_of(GithubClient).not_to receive(:main_branch_check_runs_summary_for)
    described_class.perform_now(repository.id)
  end

  # Regression: after a merge, main grading recorded the new SHA first. The
  # grader record copies the repository's carried-forward CI health ("broken")
  # but holds no CI result, and the poll early-returned on it as if CI were
  # measured -- so GitHub CI was never read for that SHA and main's CI health
  # stayed stale for hours.
  it "reads CI for a SHA whose only record came from main grading" do
    repository.update!(last_health_checked_sha: sha, last_graded_sha: sha, ci_health: "broken", grader_health: "healthy")
    MainBranchHealth::HealthCheck.record_grader_workflow(repository: repository, sha: sha, grader_health: "healthy")
    expect(MainBranchHealth::HealthCheck.find_by!(repository: repository, sha: sha)).to have_attributes(ci_health: "broken", ci_failed_checks: nil)
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true, any_cancelled?: false, failed_checks: [] })

    described_class.perform_now(repository.id)

    expect(MainBranchHealth::HealthCheck.find_by!(repository: repository, sha: sha)).to have_attributes(ci_health: "healthy", ci_failed_checks: [])
    expect(repository.reload.ci_health).to eq("healthy")
  end

  it "supersedes main repairs still in preflight when main advances" do
    repository.update!(last_health_checked_sha: "old-sha")
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: true, any_failed?: false, all_passed?: false, any_cancelled?: false, failed_checks: [] })
    allow(MainHealthChangedService).to receive(:supersede_stale_preflight_repairs!)

    described_class.perform_now(repository.id)

    expect(MainHealthChangedService).to have_received(:supersede_stale_preflight_repairs!).with(repository, head_sha: sha)
  end

  it "re-evaluates a carried-forward broken CI signal once the new SHA's checks pass" do
    # Regression: main advanced off a broken SHA, so ci_health was carried
    # forward as "broken" and last_health_checked_sha advanced to `sha` while
    # its checks were still pending. last_ci_evaluated_sha still points at the
    # OLD sha, so a later poll must re-read the now-green checks and recover —
    # rather than early-returning because main_health isn't "unknown".
    repository.update!(
      last_health_checked_sha: sha,
      last_graded_sha: sha,
      last_ci_evaluated_sha: "oldsha",
      ci_health: "broken",
      grader_health: "healthy"
    )
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    described_class.perform_now(repository.id)

    repository.reload
    expect(repository.ci_health).to eq("healthy")
    expect(repository.last_ci_evaluated_sha).to eq(sha)
    expect(repository.main_health).to eq("healthy")
  end

  it "keeps re-polling a carried-forward broken CI signal while checks stay pending" do
    repository.update!(
      last_health_checked_sha: sha,
      last_graded_sha: sha,
      last_ci_evaluated_sha: "oldsha",
      ci_health: "broken",
      grader_health: "healthy"
    )
    stub_sha(sha)

    # The job must PROCEED to re-poll (not early-return); assert the call happens.
    expect_any_instance_of(GithubClient).to receive(:main_branch_check_runs_summary_for)
      .and_return({ any?: true, pending?: true, any_failed?: false, all_passed?: false })
    described_class.perform_now(repository.id)

    repository.reload
    # Still pending → stays broken, and last_ci_evaluated_sha is NOT advanced,
    # so the next tick will re-poll again until CI is conclusive.
    expect(repository.ci_health).to eq("broken")
    expect(repository.last_ci_evaluated_sha).to eq("oldsha")
  end

  it "re-checks CI even when SHA matches if health is unknown" do
    repository.update!(last_health_checked_sha: sha, last_graded_sha: sha)
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    described_class.perform_now(repository.id)

    expect(repository.reload.ci_health).to eq("healthy")
  end

  it "returns early when the repository does not exist" do
    expect { described_class.perform_now(0) }.not_to raise_error
  end

  it "returns early for archived repositories" do
    repository.archive!
    stub_sha(sha)

    expect_any_instance_of(GithubClient).not_to receive(:branch_head_sha)
    described_class.perform_now(repository.id)
  end

  it "returns early when main branch health checking is disabled" do
    repository.update!(main_branch_health_enabled: false)

    expect_any_instance_of(GithubClient).not_to receive(:branch_head_sha)
    described_class.perform_now(repository.id)
  end

  it "returns early when the branch has no HEAD SHA" do
    allow_any_instance_of(GithubClient).to receive(:branch_head_sha).and_return(nil)
    expect_any_instance_of(GithubClient).not_to receive(:main_branch_check_runs_summary_for)

    described_class.perform_now(repository.id)
  end

  it "calls MainHealthChangedService when health transitions to broken" do
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: true, all_passed?: false })

    expect(MainHealthChangedService).to receive(:on_health_change!).with(kind_of(Repository))
    described_class.perform_now(repository.id)
  end

  it "does not call MainHealthChangedService when health was already broken" do
    repository.update!(ci_health: "broken", last_health_checked_sha: sha, last_graded_sha: sha, last_ci_evaluated_sha: sha)
    stub_sha(sha)

    expect_any_instance_of(GithubClient).not_to receive(:main_branch_check_runs_summary_for)
    expect(MainHealthChangedService).not_to receive(:on_health_change!)
    described_class.perform_now(repository.id)
  end

  it "reconciles repair jobs when health is already broken" do
    repository.update!(ci_health: "broken", last_health_checked_sha: sha, last_graded_sha: sha, last_ci_evaluated_sha: sha)
    stub_sha(sha)

    expect_any_instance_of(GithubClient).not_to receive(:main_branch_check_runs_summary_for)
    expect(MainHealthChangedService).to receive(:ensure_repair_job!).with(kind_of(Repository))
    described_class.perform_now(repository.id)
  end

  it "reconciles repair jobs when CI settles after graders already broke main" do
    repository.update!(
      last_health_checked_sha: sha,
      last_graded_sha: sha,
      ci_health: "unknown",
      grader_health: "broken"
    )
    MainBranchHealth::HealthCheck.record_grader_workflow(
      repository: repository,
      sha: sha,
      grader_health: "broken",
      grader_failed_names: [ "rspec" ]
    )
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: true, all_passed?: false, failed_checks: [] })

    expect(MainHealthChangedService).to receive(:ensure_repair_job!).with(kind_of(Repository))
    described_class.perform_now(repository.id)
  end

  it "calls MainHealthChangedService when health transitions from unknown to healthy" do
    repository.update!(last_health_checked_sha: sha, ci_health: "unknown", grader_health: "healthy")
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    expect(MainHealthChangedService).to receive(:on_health_change!).with(kind_of(Repository))
    described_class.perform_now(repository.id)
  end

  it "enqueues MainGraderWorkflowJob when the SHA has not been graded yet" do
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    expect {
      described_class.perform_now(repository.id)
    }.to have_enqueued_job(MainGraderWorkflowJob).with(repository.id, sha)
  end

  it "passes the previous main SHA to target-health maintenance on main branch updates" do
    repository.update!(last_health_checked_sha: "oldmain123", last_graded_sha: "oldergraded")
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    expect {
      described_class.perform_now(repository.id)
    }.to have_enqueued_job(MainGraderWorkflowJob).with(repository.id, sha, previous_main_sha: "oldmain123")
  end

  it "keeps broken grader_health while the main grader workflow is pending on a new SHA" do
    repository.update!(last_health_checked_sha: "oldsha", grader_health: "broken")
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    described_class.perform_now(repository.id)

    expect(repository.reload.grader_health).to eq("broken")
  end

  it "resets non-broken grader_health while the main grader workflow is pending on a new SHA" do
    repository.update!(last_health_checked_sha: "oldsha", grader_health: "healthy")
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true })

    described_class.perform_now(repository.id)

    expect(repository.reload.grader_health).to eq("unknown")
  end

  it "does not enqueue MainGraderWorkflowJob when the SHA has already been graded" do
    repository.update!(last_health_checked_sha: sha, last_graded_sha: sha, last_ci_evaluated_sha: sha, ci_health: "healthy", grader_health: "healthy")
    stub_sha(sha)

    expect {
      described_class.perform_now(repository.id)
    }.not_to have_enqueued_job(MainGraderWorkflowJob)
  end

  it "enqueues MainGraderWorkflowJob when SHA is current but has not been graded yet" do
    # SHA hasn't changed for CI purposes but grading hasn't run for it yet
    repository.update!(last_health_checked_sha: sha, ci_health: "healthy", grader_health: "healthy")
    stub_sha(sha)
    stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true, failed_checks: [] })

    expect {
      described_class.perform_now(repository.id)
    }.to have_enqueued_job(MainGraderWorkflowJob).with(repository.id, sha)
  end

  describe "MainBranchHealth::HealthCheck recording" do
    it "records a ci_poll health check when ci_health is determined" do
      stub_sha(sha)
      stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true, failed_checks: [] })

      expect {
        described_class.perform_now(repository.id)
      }.to change(MainBranchHealth::HealthCheck, :count).by(1)

      check = MainBranchHealth::HealthCheck.last
      expect(check.source).to eq("ci_poll")
      expect(check.sha).to eq(sha)
      expect(check.ci_health).to eq("healthy")
      expect(check.repository).to eq(repository)
    end

    it "records failed_checks from the GitHub summary" do
      failed = [{ name: "RSpec", url: "https://github.com/check/42" }]
      stub_sha(sha)
      stub_check_runs({ any?: true, pending?: false, any_failed?: true, all_passed?: false, failed_checks: failed })

      described_class.perform_now(repository.id)

      check = MainBranchHealth::HealthCheck.last
      expect(check.ci_health).to eq("broken")
      expect(check.ci_failed_checks).to eq([{ "name" => "RSpec", "url" => "https://github.com/check/42" }])
    end

    it "does not duplicate terminal CI records while the main grader is still pending" do
      failed = [{ name: "RSpec", url: "https://github.com/check/42" }]
      repository.update!(
        last_health_checked_sha: sha,
        last_ci_evaluated_sha: sha,
        last_graded_sha: "older-sha",
        ci_health: "broken",
        grader_health: "unknown"
      )
      MainBranchHealth::HealthCheck.record_ci_poll(
        repository: repository,
        sha: sha,
        ci_health: "broken",
        ci_failed_checks: failed
      )
      stub_sha(sha)
      stub_check_runs({ any?: true, pending?: false, any_failed?: true, all_passed?: false, failed_checks: failed })

      expect {
        described_class.perform_now(repository.id)
      }.not_to change(MainBranchHealth::HealthCheck, :count)
    end

    it "does not record a health check when checks are still pending" do
      stub_sha(sha)
      stub_check_runs({ any?: true, pending?: true, any_failed?: false, all_passed?: false, failed_checks: [] })

      expect {
        described_class.perform_now(repository.id)
      }.not_to change(MainBranchHealth::HealthCheck, :count)
    end

    it "records a health check when no CI checks exist" do
      stub_sha(sha)
      stub_check_runs({ any?: false, pending?: false, any_failed?: false, all_passed?: false, failed_checks: [] })

      expect {
        described_class.perform_now(repository.id)
      }.to change(MainBranchHealth::HealthCheck, :count).by(1)

      check = MainBranchHealth::HealthCheck.last
      expect(check.ci_health).to eq("not_configured")
    end

    it "does not duplicate no-CI health records for the same SHA" do
      repository.update!(last_health_checked_sha: sha, ci_health: "not_configured")
      MainBranchHealth::HealthCheck.record_ci_poll(repository: repository, sha: sha, ci_health: "not_configured")
      stub_sha(sha)
      stub_check_runs({ any?: false, pending?: false, any_failed?: false, all_passed?: false, failed_checks: [] })

      expect {
        described_class.perform_now(repository.id)
      }.not_to change(MainBranchHealth::HealthCheck, :count)
    end
  end

  describe "GitHub outage handling" do
    def octokit_error(error_class, status:, message:)
      error_class.new(status: status, body: { message: message })
    end

    %w[ Octokit::ServerError Faraday::TimeoutError Faraday::ConnectionFailed ].each do |name|
      it "does not crash and does not change ci_health on a single transient #{name}" do
        repository.update!(ci_health: "healthy", last_health_checked_sha: sha, last_ci_evaluated_sha: sha, last_graded_sha: sha)
        error = name == "Octokit::ServerError" ? octokit_error(Octokit::ServerError, status: 502, message: "Bad Gateway") : name.constantize.new("transient failure")
        allow_any_instance_of(GithubClient).to receive(:branch_head_sha).and_raise(error)

        expect { described_class.perform_now(repository.id) }.not_to raise_error

        repository.reload
        expect(repository.ci_health).to eq("healthy")
        expect(repository.main_health_poll_error_streak).to eq(1)
        expect(repository.last_main_health_poll_error_at).to be_present
      end
    end

    it "does not degrade or crash on a single transient error from the check-runs summary call" do
      # last_ci_evaluated_sha deliberately stale so the job proceeds past the
      # early-return guard and actually calls main_branch_check_runs_summary_for.
      repository.update!(ci_health: "broken", last_health_checked_sha: sha, last_ci_evaluated_sha: "oldsha", last_graded_sha: sha)
      stub_sha(sha)
      allow_any_instance_of(GithubClient).to receive(:main_branch_check_runs_summary_for)
        .and_raise(octokit_error(Octokit::ServerError, status: 503, message: "Service Unavailable"))

      expect(MainHealthChangedService).not_to receive(:on_health_change!)
      expect { described_class.perform_now(repository.id) }.not_to raise_error

      repository.reload
      expect(repository.ci_health).to eq("broken")
      expect(repository.main_health_poll_error_streak).to eq(1)
    end

    it "does not degrade ci_health when it is not already broken, even after a sustained outage" do
      repository.update!(ci_health: "healthy", last_health_checked_sha: sha, last_ci_evaluated_sha: sha, last_graded_sha: sha)
      allow_any_instance_of(GithubClient).to receive(:branch_head_sha)
        .and_raise(octokit_error(Octokit::ServerError, status: 502, message: "Bad Gateway"))

      expect(MainHealthChangedService).not_to receive(:on_health_change!)
      Repository::MAIN_HEALTH_POLL_ERROR_STREAK_THRESHOLD.times do
        described_class.perform_now(repository.id)
      end

      expect(repository.reload.ci_health).to eq("healthy")
    end

    it "degrades an already-broken ci_health to inconclusive after N consecutive transient errors and fires the health-change path" do
      repository.update!(ci_health: "broken", last_health_checked_sha: sha, last_ci_evaluated_sha: sha, last_graded_sha: sha)
      allow_any_instance_of(GithubClient).to receive(:branch_head_sha)
        .and_raise(octokit_error(Octokit::ServerError, status: 502, message: "Bad Gateway"))

      threshold = Repository::MAIN_HEALTH_POLL_ERROR_STREAK_THRESHOLD
      (threshold - 1).times { described_class.perform_now(repository.id) }
      expect(repository.reload.ci_health).to eq("broken")

      expect(MainHealthChangedService).to receive(:on_health_change!).with(kind_of(Repository))
      described_class.perform_now(repository.id)

      repository.reload
      expect(repository.ci_health).to eq("inconclusive")
      expect(repository.main_health_poll_error_streak).to eq(threshold)
    end

    it "resets the error streak and evaluates normally once a poll succeeds again after an outage" do
      # last_ci_evaluated_sha deliberately stale (carried-forward broken signal
      # awaiting re-evaluation) so the job proceeds past the early-return guard.
      repository.update!(
        ci_health: "broken",
        last_health_checked_sha: sha,
        last_ci_evaluated_sha: "oldsha",
        last_graded_sha: sha,
        main_health_poll_error_streak: 2,
        last_main_health_poll_error_at: 1.hour.ago
      )
      stub_sha(sha)
      stub_check_runs({ any?: true, pending?: false, any_failed?: false, all_passed?: true, failed_checks: [] })

      described_class.perform_now(repository.id)

      repository.reload
      expect(repository.main_health_poll_error_streak).to eq(0)
      expect(repository.ci_health).to eq("healthy")
    end

    it "still marks ci_health broken for a genuinely failing check run regardless of poll-error tracking" do
      repository.update!(main_health_poll_error_streak: 2, last_health_checked_sha: sha, last_ci_evaluated_sha: sha, last_graded_sha: sha)
      stub_sha(sha)
      stub_check_runs({ any?: true, pending?: false, any_failed?: true, all_passed?: false, any_cancelled?: false, failed_checks: [] })

      described_class.perform_now(repository.id)

      repository.reload
      expect(repository.ci_health).to eq("broken")
      expect(repository.main_health_poll_error_streak).to eq(0)
    end
  end
end
