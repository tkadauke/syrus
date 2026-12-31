require "rails_helper"

RSpec.describe PollAllPullRequestsJob do
  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user) }

  it "fans out to PollPullRequestJob only over open Jobs that have a Syrus PR" do
    open_with_pr = Factories.job_record(repository: repo, issue_number: 1, pr_number: 1)
    Factories.job_record(repository: repo, issue_number: 2) # open, no PR
    Factories.job_record(repository: repo, issue_number: 3, pr_number: 3).close_with_reason!("cancelled")

    expect(poll_args_for(PollPullRequestJob)).to contain_exactly([ open_with_pr.id ])
  end

  it "stays within the PR feedback poll budget" do
    create_pollable_job_ids(100, GithubPollingBudget::PR_FEEDBACK_LIMIT + 5)
    poll_args = poll_args_for(PollPullRequestJob)
    recorded_ids = Job.where.not(pr_feedback_poll_selected_at: nil).ids
    expect(poll_args.count).to eq(GithubPollingBudget::PR_FEEDBACK_LIMIT)
    expect(recorded_ids.size).to eq(GithubPollingBudget::PR_FEEDBACK_LIMIT)
    expect(poll_args.map(&:first)).to match_array(recorded_ids)
  end

  it "eventually selects every non-urgent Job despite sustained newer updates" do
    original_ids = create_pollable_job_ids(1_000, GithubPollingBudget::PR_FEEDBACK_LIMIT + 5)
    selected_ids = []

    3.times do |tick|
      newer = Factories.job_record(repository: repo, issue_number: 2_000 + tick)
      newer.update_columns(pr_number: 2_000 + tick, updated_at: Time.current)
      selected_ids.concat(poll_args_for(PollPullRequestJob).map(&:first))
    end

    expect(selected_ids).to include(*original_ids)
  end

  it "reserves eventual service for non-urgent Jobs while prioritizing urgent work" do
    urgent_ids = create_pollable_job_ids(3_000, GithubPollingBudget::PR_FEEDBACK_LIMIT, state: "running")
    routine = Factories.job_record(repository: repo, issue_number: 4_000, state: "implemented")
    routine.update_columns(pr_number: 4_000, updated_at: 1.hour.ago)

    selected_ids = travel_to(Time.at((routine.id % 6) * GithubPollingBudget::BASE_TICK_SECONDS)) do
      poll_args_for(PollPullRequestJob).map(&:first)
    end

    expect(selected_ids).to include(routine.id)
    expect(selected_ids.count { |id| urgent_ids.include?(id) }).to eq(GithubPollingBudget::PR_FEEDBACK_LIMIT - 1)
  end

  it "skips PR feedback polling while the repository's GitHub App installation is rate-limited" do
    installation = Factories.installation(
      user: user,
      account_login: repo.owner,
      gh_rate_limit_remaining: 0,
      gh_rate_limit_limit: 5_000,
      gh_rate_limit_reset_at: 30.minutes.from_now,
      gh_rate_limit_resource: "core",
      gh_rate_limit_observed_at: Time.current
    )
    repo.update!(installation: installation)
    Factories.job_record(repository: repo, issue_number: 10, pr_number: 10)

    expect(poll_args_for(PollPullRequestJob)).to be_empty
  end

  it "fans out to PollExternalPrJob for open Jobs with only an external PR" do
    open_external_only = Factories.job_record(repository: repo, issue_number: 4, external_pr_number: 10)
    # PollPullRequestJob owns the Job with both PRs.
    Factories.job_record(repository: repo, issue_number: 5, pr_number: 5, external_pr_number: 11)
    Factories.job_record(repository: repo, issue_number: 6, external_pr_number: 12).close_with_reason!("preempted")

    expect(poll_args_for(PollExternalPrJob)).to contain_exactly([ open_external_only.id ])
  end

  it "skips external and fork PR polling while the repository's GitHub App installation is rate-limited" do
    installation = Factories.installation(
      user: user,
      account_login: repo.owner,
      gh_rate_limit_remaining: 0,
      gh_rate_limit_reset_at: 30.minutes.from_now,
      gh_rate_limit_observed_at: Time.current
    )
    repo.update!(installation: installation)
    Factories.job_record(repository: repo, issue_number: 11, external_pr_number: 11)
    Factories.job_record(repository: repo, issue_number: 12, fork_review_pr_number: 12)

    expect(poll_args_for(PollExternalPrJob, PollForkReviewPrJob)).to be_empty
  end

  it "fans out to PollExternalPrJob for external_pr kind Jobs even when pr_number is also set" do
    # external_pr kind — polled by PollExternalPrJob regardless of pr_number
    external_pr_no_syrus_pr = Job.create!(user: user, repository: repo,
                                          kind: "external_pr", state: "implemented",
                                          external_pr_number: 40)
    external_pr_with_syrus_pr = Job.create!(user: user, repository: repo,
                                            kind: "external_pr", state: "implemented",
                                            external_pr_number: 41)
    external_pr_with_syrus_pr.update_columns(pr_number: 55)

    expect(poll_args_for(PollExternalPrJob)).to contain_exactly(
      [ external_pr_no_syrus_pr.id ], [ external_pr_with_syrus_pr.id ]
    )
  end

  it "fans out to PollForkReviewPrJob for open Jobs in fork review mode (fork_review_pr_number set, no pr_number)" do
    upstream = Factories.repository(user: user)
    fork_in_review = Factories.job_record(repository: repo, issue_number: 7, target_repository: upstream, fork_review_pr_number: 20)
    # PollPullRequestJob takes over once the upstream PR exists.
    Factories.job_record(repository: repo, issue_number: 8, target_repository: upstream, fork_review_pr_number: 21, pr_number: 22)
    Factories.job_record(repository: repo, issue_number: 9, target_repository: upstream, fork_review_pr_number: 23)
      .close_with_reason!("cancelled")

    expect(poll_args_for(PollForkReviewPrJob)).to contain_exactly([ fork_in_review.id ])
  end

  # Check inclusion and exclusion on the same tick, before selection timestamps change.
  def poll_args_for(*job_classes)
    queue = ActiveJob::Base.queue_adapter.enqueued_jobs
    queue.clear
    described_class.perform_now
    queue.filter_map { |entry| entry[:args] if job_classes.include?(entry[:job]) }
  end

  # Use one factory row for model defaults. The poller only reads persisted
  # Jobs, so the rest of the batch can skip creation events and broadcasts.
  def create_pollable_job_ids(first_number, count, state: "queued")
    first = Factories.job_record(repository: repo, issue_number: first_number, pr_number: first_number, state: state)
    defaults = first.attributes.except("id", "issue_number", "pr_number", "created_at", "updated_at")
    rows = (1...count).map do |offset|
      number = first_number + offset
      defaults.merge("issue_number" => number, "pr_number" => number, "updated_at" => Time.current)
    end
    Job.insert_all!(rows)
    ids = repo.jobs.where(issue_number: first_number...(first_number + count)).ids
    expect(ids.size).to eq(count)
    ids
  end
end
