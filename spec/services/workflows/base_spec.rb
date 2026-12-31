require "rails_helper"

RSpec.describe Workflows::Base do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user) }

  describe ".plugin_workflow_artifacts" do
    let_it_be(:job) { Factories.job_record(repository:) }

    before { allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original }

    it "merges enabled plugin contributions before workflow creation" do
      first = Class.new { def self.for_job(job) = { "one" => job.id } }
      second = Class.new { def self.for_job(job) = { "two" => job.slug } }
      allow(Syrus::PluginRegistry).to receive(:providers_for).with(:workflow_artifact_contributor).and_return([ first, second ])

      expect(described_class.plugin_workflow_artifacts(job)).to eq("one" => job.id, "two" => job.slug)
    end

    it "isolates a failing optional contributor" do
      broken = class_double("BrokenContributor")
      healthy = class_double("HealthyContributor", for_job: { "seed" => "ready" })
      allow(broken).to receive(:for_job).and_raise("unavailable")
      allow(Syrus::PluginRegistry).to receive(:providers_for).with(:workflow_artifact_contributor).and_return([ broken, healthy ])

      expect(described_class.plugin_workflow_artifacts(job)).to eq("seed" => "ready")
    end
  end

  describe ".solid_queue_priority" do
    Job::PRIORITIES.each do |job_priority|
      it "dispatches at the job's priority (#{job_priority}) when the workflow priority is left at the default" do
        job = Factories.job(user: user, repository: repository, priority: job_priority)
        workflow = job.workflows.first
        expect(workflow.priority).to eq("medium")

        expect(described_class.solid_queue_priority(workflow)).to eq(job.solid_queue_priority)
      end
    end

    it "overrides the job's priority when the workflow sets its own" do
      job = Factories.job(user: user, repository: repository, priority: "high")
      workflow = job.workflows.first
      workflow.update!(priority: "low")

      expect(described_class.solid_queue_priority(workflow)).to eq(Job::PRIORITY_TO_SQ["low"])
      expect(described_class.solid_queue_priority(workflow)).not_to eq(job.solid_queue_priority)
    end

    it "returns a lower integer (higher precedence) for an urgent workflow than a medium job" do
      job = Factories.job(user: user, repository: repository, priority: "medium")
      workflow = job.workflows.first
      workflow.update!(priority: "urgent")

      expect(described_class.solid_queue_priority(workflow)).to be < job.solid_queue_priority
    end
  end
end
