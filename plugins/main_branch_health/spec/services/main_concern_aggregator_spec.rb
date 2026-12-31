require "rails_helper"

RSpec.describe MainConcernAggregator do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, main_branch_health_enabled: true, main_branch_repair_enabled: true, main_branch_repair_blocks_work: true) }
  let(:sha) { "abc123" }

  def create_report(repo: repository, **overrides)
    job = Factories.job_with_run(repository: repo, state: "running")
    workflow = job.latest_workflow
    run = workflow.first_step.runs.sole
    MainBranchHealth::ConcernReport.create!({
      repository: repo,
      job: job,
      workflow: workflow,
      run: run,
      observed_sha: repo.last_health_checked_sha,
      reason: "graders failing in files I did not touch"
    }.merge(overrides))
  end

  describe ".check!" do
    before { repository.update!(last_health_checked_sha: sha) }

    context "when below threshold" do
      before { AppSetting.current.update!(main_concern_report_threshold: 2) }

      it "does not change repository health with only one report" do
        create_report
        expect {
          described_class.check!(repository)
        }.not_to change { repository.reload.grader_health }
      end

      it "does not pause landing" do
        create_report
        expect {
          described_class.check!(repository)
        }.not_to change { repository.reload.landing_paused }
      end
    end

    context "when threshold is met" do
      before { AppSetting.current.update!(main_concern_report_threshold: 2) }

      it "sets grader_health to broken" do
        2.times { create_report }
        expect {
          described_class.check!(repository)
        }.to change { repository.reload.grader_health }.to("broken")
      end

      it "notifies the repository owner that main is broken" do
        2.times { create_report }
        expect {
          described_class.check!(repository)
        }.to change { Notification.where(user: user, kind: "main_broken").count }.by(1)
      end

      it "pauses landing via MainHealthChangedService" do
        2.times { create_report }
        expect {
          described_class.check!(repository)
        }.to change { repository.reload.landing_paused }.to(true)
      end

      it "records an auditable concern-quorum health check" do
        create_report(failing_tests: [ "rspec" ])
        create_report(failing_tests: [ "react-tests", "rspec" ])

        expect {
          described_class.check!(repository)
        }.to change { MainBranchHealth::HealthCheck.where(repository: repository, source: "concern_quorum").count }.by(1)

        check = MainBranchHealth::HealthCheck.where(repository: repository, source: "concern_quorum").last
        expect(check).to have_attributes(
          sha: sha,
          ci_health: repository.ci_health,
          grader_health: "broken"
        )
        expect(check.grader_failed_names).to contain_exactly("rspec", "react-tests")
      end

      it "does not override a conclusive healthy grader result for the same SHA" do
        repository.update!(ci_health: "healthy", grader_health: "healthy")
        MainBranchHealth::HealthCheck.record_grader_workflow(
          repository: repository,
          sha: sha,
          grader_health: "healthy"
        )
        2.times { create_report }

        repository.update!(landing_paused: true)
        expect {
          described_class.check!(repository)
        }.not_to change { [ repository.reload.grader_health, repository.landing_paused ] }
      end

      it "only counts reports observed against the current checked SHA" do
        create_report(observed_sha: "old-sha")
        create_report

        expect {
          described_class.check!(repository)
        }.not_to change { repository.reload.grader_health }
      end
    end

    context "when repository main_health is already broken" do
      before do
        repository.update!(ci_health: "broken")
        AppSetting.current.update!(main_concern_report_threshold: 2)
      end

      it "skips the aggregation entirely" do
        2.times { create_report }
        expect {
          described_class.check!(repository)
        }.not_to change { [ repository.reload.grader_health, repository.landing_paused, Notification.count ] }
      end
    end

    context "with reports outside the 30-minute window" do
      before { AppSetting.current.update!(main_concern_report_threshold: 2) }

      it "does not count old reports toward the threshold" do
        create_report(created_at: 31.minutes.ago)
        create_report

        expect {
          described_class.check!(repository)
        }.not_to change { repository.reload.grader_health }
      end
    end

    context "with a configurable threshold" do
      it "fires at threshold=3 when 3 reports exist" do
        AppSetting.current.update!(main_concern_report_threshold: 3)
        3.times { create_report }
        expect {
          described_class.check!(repository)
        }.to change { repository.reload.grader_health }.to("broken")
      end

      it "does not fire at threshold=3 when only 2 reports exist" do
        AppSetting.current.update!(main_concern_report_threshold: 3)
        2.times { create_report }
        expect {
          described_class.check!(repository)
        }.not_to change { repository.reload.grader_health }
      end
    end
  end
end
