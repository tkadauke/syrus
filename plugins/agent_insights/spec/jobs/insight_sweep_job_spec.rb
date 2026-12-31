require "rails_helper"

RSpec.describe InsightSweepJob do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  def enable_agent_insights!
    PluginRecord.find_or_create_by!(name: "agent_insights").update!(enabled: true, disableable: true)
  end

  def enable_config(repo, **attrs)
    AgentInsights::ScheduleConfig.create!({
      repository: repo,
      enabled: true,
      min_jobs_since_last_run: 3,
      max_jobs_since_last_run: 10
    }.merge(attrs))
  end

  def closed_coding_job(repo)
    Factories.job_record(user: repo.user, repository: repo, state: "closed")
  end

  it "does nothing when the agent_insights feature is off" do
    enable_config(repository)
    3.times { closed_coding_job(repository) }

    described_class.perform_now

    expect(repository.jobs.where(kind: "agent_insight")).to be_empty
  end

  context "when agent_insights is enabled" do
    before { enable_agent_insights! }

    it "resolves obsolete remove-memory suggestions outside read requests" do
      memory = AgentMemory::Entry.create!(user: user, kind: "project_fact", scope: "repository",
        scope_id: repository.id, content: "Obsolete advice")
      suggestion = AgentInsights::Suggestion.create!(
        job: closed_coding_job(repository), repository: repository, title: "Remove stale advice",
        category: "configuration", severity: "low", confidence: 0.9,
        proposal_type: "remove_memory", target_memory: memory, stale_memory_evidence: "Fixed"
      )
      memory.soft_delete_by!(user)

      expect { described_class.perform_now }.to change { suggestion.reload.state }.from("pending").to("accepted")
    end

    it "skips repos with count below min" do
      enable_config(repository, min_jobs_since_last_run: 5)
      4.times { closed_coding_job(repository) }

      described_class.perform_now

      expect(repository.jobs.where(kind: "agent_insight")).to be_empty
    end

    it "enqueues for repos with count at min" do
      enable_config(repository, min_jobs_since_last_run: 3)
      3.times { closed_coding_job(repository) }

      described_class.perform_now

      expect(repository.jobs.where(kind: "agent_insight").sole.workflows.last.trigger_kind).to eq("agent_insight")
    end

    it "enqueues for repos with count above min" do
      enable_config(repository, min_jobs_since_last_run: 3)
      5.times { closed_coding_job(repository) }

      described_class.perform_now

      expect(repository.jobs.where(kind: "agent_insight").sole.workflows.last.trigger_kind).to eq("agent_insight")
    end

    it "skips repos whose AgentInsights::ScheduleConfig is disabled" do
      AgentInsights::ScheduleConfig.create!(repository: repository, enabled: false, min_jobs_since_last_run: 1, max_jobs_since_last_run: 5)
      3.times { closed_coding_job(repository) }

      described_class.perform_now

      expect(repository.jobs.where(kind: "agent_insight")).to be_empty
    end

    it "skips archived repositories" do
      enable_config(repository, min_jobs_since_last_run: 1)
      closed_coding_job(repository)
      repository.archive!

      described_class.perform_now

      expect(repository.jobs.where(kind: "agent_insight")).to be_empty
    end

    it "processes multiple repositories independently" do
      repo2 = Factories.repository(user: user)
      enable_config(repository, min_jobs_since_last_run: 3)
      enable_config(repo2, min_jobs_since_last_run: 3)

      3.times { closed_coding_job(repository) }
      2.times { closed_coding_job(repo2) }  # below min for repo2

      described_class.perform_now

      expect(repository.jobs.where(kind: "agent_insight").sole.workflows.last.trigger_kind).to eq("agent_insight")
      expect(repo2.jobs.where(kind: "agent_insight")).to be_empty
    end

    it "isolates one repo's failure from the rest" do
      repo2 = Factories.repository(user: user)
      enable_config(repository, min_jobs_since_last_run: 1)
      enable_config(repo2, min_jobs_since_last_run: 1)
      closed_coding_job(repository)
      closed_coding_job(repo2)

      # Fail only this repository at the host launch boundary.
      allow(Syrus::Host::WorkLauncher).to receive(:create_and_start!).and_call_original
      allow(Syrus::Host::WorkLauncher).to receive(:create_and_start!)
        .with(hash_including(job: have_attributes(repository_id: repository.id))).and_raise("launch failed")

      described_class.perform_now

      expect(repository.jobs.where(kind: "agent_insight")).to be_empty
      expect(repo2.jobs.where(kind: "agent_insight").sole.workflows.last.trigger_kind).to eq("agent_insight")
    end
  end
end
