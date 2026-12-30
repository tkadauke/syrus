require "rails_helper"

RSpec.describe ScheduledTasks::PrPileupPolicies do
  describe ".for" do
    it "returns SkipPolicy for 'skip'" do
      expect(described_class.for("skip")).to eq(ScheduledTasks::PrPileupPolicies::SkipPolicy)
    end

    it "returns ReplacePolicy for 'replace'" do
      expect(described_class.for("replace")).to eq(ScheduledTasks::PrPileupPolicies::ReplacePolicy)
    end

    it "returns PilePolicy for 'pile'" do
      expect(described_class.for("pile")).to eq(ScheduledTasks::PrPileupPolicies::PilePolicy)
    end

    it "raises ConfigurationError for unknown policy names" do
      expect { described_class.for("queue") }
        .to raise_error(ScheduledTasks::PrPileupPolicies::ConfigurationError)
    end
  end

  let(:user) { Factories.user(github_token: "ghp_x") }
  let(:repository) { Factories.repository(user: user) }
  let(:task) do
    ScheduledTasks::Task.create!(
      user: user, repository: repository,
      name: "Weekly scan", prompt: "Scan it.",
      kind: "cron", cron_expression: "0 9 * * 1", pr_pileup_policy: "skip"
    )
  end
  let(:now) { Time.current.change(usec: 0) }
  let(:fire_service) { ScheduledTasks::Fire.new(task, now:) }
  let(:occurrence) { task.occurrences.create!(due_at: now) }
  let(:prior) do
    earlier = task.occurrences.create!(due_at: now - 1.hour)
    Factories.job(repository:, user:, kind: "cron", issue_number: nil, pr_number: 99,
      scheduled_task_id: task.id, scheduled_task_occurrence_id: earlier.id)
  end

  describe ScheduledTasks::PrPileupPolicies::SkipPolicy do
    it "returns nil when no open PR exists" do
      policy = described_class.new(task, fire_service: fire_service, occurrence: occurrence)
      expect(policy.check_pileup).to be_nil
    end

    it "returns a skipped Result and stamps the fire when a prior PR is open" do
      prior
      policy = described_class.new(task, fire_service: fire_service, occurrence: occurrence)

      result = policy.check_pileup
      expect(result).not_to be_nil
      expect(task.reload.last_fired_at).to eq(now)
      expect(result.skipped).to be true
      expect(result.reason).to eq("prior_pr_open")
    end
  end

  describe ScheduledTasks::PrPileupPolicies::ReplacePolicy do
    it "closes only prior PRs and returns nil" do
      prior
      later = task.occurrences.create!(due_at: now + 1.hour)
      newer = Factories.job(repository:, user:, kind: "cron", issue_number: nil, pr_number: 100,
        scheduled_task_id: task.id, scheduled_task_occurrence_id: later.id)
      close = stub_request(:patch, "https://api.github.com/repos/#{repository.slug}/pulls/99")
        .with(body: hash_including("state" => "closed")).to_return(status: 200, body: "{}")
      policy = described_class.new(task, fire_service: fire_service, occurrence: occurrence)

      expect(policy.check_pileup).to be_nil
      expect(close).to have_been_requested
      expect(prior.reload.closure_reason).to eq("replaced_by_scheduled_task")
      expect(newer.reload.state).not_to eq("closed")
    end
  end

  describe ScheduledTasks::PrPileupPolicies::PilePolicy do
    it "always returns nil (fire proceeds)" do
      prior
      policy = described_class.new(task, fire_service: fire_service, occurrence: occurrence)

      expect(policy.check_pileup).to be_nil
      expect(prior.reload.state).not_to eq("closed")
    end
  end
end
