require "rails_helper"

RSpec.describe Metrics::WorkerSource do
  subject(:source) { described_class.new }

  def sample(hostname:, role: "worker", observed_at: Time.current, **attrs)
    WorkerHostHealthSample.create!(
      hostname: hostname, role: role, version: "abc123", observed_at: observed_at, **attrs
    )
  end

  describe "#worker_cpu_percentages" do
    it "returns the latest sample's CPU percentage per worker identity" do
      sample(hostname: "worker-a", cpu_used_percent: 10.0, observed_at: 10.minutes.ago) # stale
      sample(hostname: "worker-a", cpu_used_percent: 87.5)
      sample(hostname: "worker-b", cpu_used_percent: 12.0)

      expect(source.worker_cpu_percentages.transform_values(&:value)).to eq("worker-a" => 87.5, "worker-b" => 12.0)
    end

    it "anchors restarted pod hostnames to one worker storage key" do
      sample(hostname: "worker-old", worker_storage_key: "storage-a", cpu_used_percent: 20.0, observed_at: 1.minute.ago)
      sample(hostname: "worker-new", worker_storage_key: "storage-a", cpu_used_percent: 65.0, observed_at: 10.seconds.ago)

      readings = source.worker_cpu_percentages
      expect(readings.transform_values(&:value)).to eq("storage-a" => 65.0)
      expect(readings.fetch("storage-a").hostname).to eq("worker-new")
      expect(readings.fetch("storage-a").storage_key).to eq("storage-a")
    end

    it "excludes hosts with no recent sample" do
      sample(hostname: "worker-a", cpu_used_percent: 10.0, observed_at: 10.minutes.ago)

      expect(source.worker_cpu_percentages).to eq({})
    end

    it "ignores non-worker roles" do
      sample(hostname: "web-a", role: "web", cpu_used_percent: 50.0)

      expect(source.worker_cpu_percentages).to eq({})
    end
  end

  describe "#worker_memory_percentages" do
    it "returns the latest sample's memory percentage per worker identity" do
      sample(hostname: "worker-a", memory_used_percent: 42.0)
      sample(hostname: "worker-b", memory_used_percent: 30.0)

      expect(source.worker_memory_percentages.transform_values(&:value)).to eq("worker-a" => 42.0, "worker-b" => 30.0)
    end
  end

  describe "#worker_disk_percentages" do
    it "returns the latest sample's data-root disk percentage per worker identity" do
      sample(hostname: "worker-a", data_root_used_percent: 10.0, observed_at: 10.minutes.ago) # stale
      sample(hostname: "worker-a", data_root_used_percent: 73.5)
      sample(hostname: "worker-b", data_root_used_percent: 25.0)

      expect(source.worker_disk_percentages.transform_values(&:value)).to eq("worker-a" => 73.5, "worker-b" => 25.0)
    end

    it "excludes hosts whose latest sample has no disk reading" do
      sample(hostname: "worker-a", data_root_used_percent: nil)

      expect(source.worker_disk_percentages).to eq({})
    end
  end

  describe "#active_agent_run_count" do
    it "counts only running agentic steps" do
      expect {
        Factories.job_with_run(step_attrs: { kind: "grader" }, run_attrs: { state: "running" })
        Factories.job_with_run(step_attrs: { kind: "implement" }, run_attrs: { state: "queued" })
      }.not_to change { source.active_agent_run_count }

      expect {
        Factories.job_with_run(step_attrs: { kind: "implement" }, run_attrs: { state: "running" })
      }.to change { source.active_agent_run_count }.by(1)
    end
  end

  describe "#max_concurrent_agent_runs" do
    it "is the instance default when no subscription is enabled" do
      AppSetting.current.update!(max_concurrent_agent_runs: 7)
      ProviderAccount.update_all(enabled: false)

      expect(source.max_concurrent_agent_runs).to eq(7)
    end

    it "sums the enabled subscriptions' caps, each defaulting to the instance setting" do
      AppSetting.current.update!(max_concurrent_agent_runs: 2)
      ProviderAccount.delete_all
      user = Factories.user
      user.provider_accounts.create!(provider_key: "claude", authentication_kind: "oauth_token", credential_payload: { "claude_oauth_token" => "a" }, label: "A", position: 0)
      user.provider_accounts.create!(provider_key: "claude", authentication_kind: "oauth_token", credential_payload: { "claude_oauth_token" => "b" }, label: "B", position: 1, max_concurrent_runs: 5)

      expect(source.max_concurrent_agent_runs).to eq(7)
    end

    it "is unlimited when any enabled subscription is uncapped" do
      ProviderAccount.delete_all
      user = Factories.user
      user.provider_accounts.create!(provider_key: "claude", authentication_kind: "oauth_token", credential_payload: { "claude_oauth_token" => "a" }, label: "A", position: 0, max_concurrent_runs: 0)

      expect(source.max_concurrent_agent_runs).to eq(0)
    end
  end

  describe "#finished_steps" do
    it "has a covering index matching the metrics sampler window query" do
      index = ActiveRecord::Base.connection.indexes(:steps).find do |candidate|
        candidate.columns.first(4) == %w[state finished_at kind started_at]
      end

      expect(index).to be_present, "expected a covering index on steps(state, finished_at, kind, started_at)"
    end
  end
end
