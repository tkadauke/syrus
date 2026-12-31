require "rails_helper"

RSpec.describe CiRepair::FailingCheckComparison do
  let_it_be(:repository) { Factories.repository }
  let_it_be(:job) do
    Factories.job_record(
      repository: repository,
      pr_checks_failing_names: [ "rspec", { "name" => "frontend" } ]
    )
  end

  def record_health!(sha:, ci_failed_checks: nil, grader_failed_names: nil, source: "ci_poll")
    MainBranchHealth::HealthCheck.create!(
      repository: repository,
      sha: sha,
      checked_at: Time.current,
      source: source,
      ci_failed_checks: ci_failed_checks,
      grader_failed_names: grader_failed_names
    )
  end

  it "returns only failures introduced relative to every record for the requested base" do
    record_health!(sha: "base", ci_failed_checks: [ { "name" => " rspec " } ])
    record_health!(sha: "base", grader_failed_names: [ { name: "lint" }, "rspec", nil ])

    job.update!(pr_checks_failing_names: [ "rspec", { "name" => "frontend" }, "", "frontend" ])

    expect(described_class.call(job: job, base_sha: "base")).to eq([ "frontend" ])
  end

  it "returns nil when the pull request has no named failures" do
    job.update!(pr_checks_failing_names: [ "", { "name" => nil } ])

    expect(described_class.call(job: job, base_sha: "base")).to be_nil
  end

  it "returns nil when no base health evidence exists" do
    expect(described_class.call(job: job, base_sha: "missing")).to be_nil
  end

  it "falls back to the newest repository health record when the requested SHA is unknown" do
    record_health!(sha: "older", ci_failed_checks: [ "rspec" ])
    record_health!(sha: "newer", ci_failed_checks: [ "rspec", "frontend" ])

    expect(described_class.call(job: job, base_sha: "missing")).to be_nil
  end

  # Regression: a merge's grader-run health record stores no CI results
  # (ci_failed_checks nil), and its empty CI list read as "main's CI passed".
  # A cron job's PR then saw main's own red React shard as introduced and
  # opened a CI repair for a failure it had inherited.
  it "reads CI failures from the newest CI result when the base has only a grader record" do
    job.update!(pr_checks_failing_names: [ "react (1/3)" ])
    record_health!(sha: "old-main-sha", ci_failed_checks: [ { "name" => "react (1/3)" } ])
    record_health!(sha: "base-sha", source: "grader_workflow", ci_failed_checks: nil, grader_failed_names: [ "react-tests-ci" ])

    expect(described_class.call(job: job, base_sha: "base-sha")).to be_nil
  end

  it "still uses the grader record's failures alongside the newest CI result" do
    job.update!(pr_checks_failing_names: [ "react (1/3)", "rspec" ])
    record_health!(sha: "old-main-sha", ci_failed_checks: [ { "name" => "react (1/3)" } ])
    record_health!(sha: "base-sha", source: "grader_workflow", ci_failed_checks: nil, grader_failed_names: [ "rspec" ])

    expect(described_class.call(job: job, base_sha: "base-sha")).to be_nil
  end

  it "prefers a stacked parent's failures over repository health when requested" do
    parent = Factories.job_record(
      repository: repository,
      issue_number: 41,
      pr_checks_failing_names: [ { "name" => "rspec" } ]
    )
    job.update!(parent_job: parent)
    record_health!(sha: "main", ci_failed_checks: [ "frontend" ])

    expect(
      described_class.call(job: job, base_sha: "parent-head", stacked_parent_fallback: true)
    ).to eq([ "frontend" ])
  end

  it "does not use the stacked parent unless its fallback is requested" do
    parent = Factories.job_record(
      repository: repository,
      issue_number: 41,
      pr_checks_failing_names: [ "rspec" ]
    )
    job.update!(parent_job: parent)
    record_health!(sha: "main", ci_failed_checks: [ "frontend" ])

    expect(described_class.call(job: job, base_sha: "parent-head")).to eq([ "rspec" ])
  end

  # Regression: a stacked child's base is its parent's PR branch, which never
  # gets a health record. With the parent's checks settled and clean at that
  # very SHA, the child's own failures are introduced -- before, nothing could
  # say so and the child's CI repair was suppressed for good.
  context "with a stacked parent whose checks were read at the base" do
    def parent_with(state:, sha: "parent-head", failing: [])
      Factories.job_record(
        repository: repository, issue_number: 41,
        pr_checks_sha: sha, pr_checks_state: state, pr_checks_failing_names: failing
      )
    end

    %w[passing unknown].each do |state|
      it "treats a #{state} parent snapshot at the base as a clean base" do
        job.update!(parent_job: parent_with(state: state))

        expect(
          described_class.call(job: job, base_sha: "parent-head", stacked_parent_fallback: true)
        ).to eq(%w[rspec frontend])
      end
    end

    it "does not trust a pending parent snapshot" do
      job.update!(parent_job: parent_with(state: "pending"))

      expect(described_class.call(job: job, base_sha: "parent-head", stacked_parent_fallback: true)).to be_nil
    end

    it "does not trust a parent snapshot taken at another SHA" do
      job.update!(parent_job: parent_with(state: "passing", sha: "older-head"))

      expect(described_class.call(job: job, base_sha: "parent-head", stacked_parent_fallback: true)).to be_nil
    end
  end
end
