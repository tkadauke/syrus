require "rails_helper"

RSpec.describe SyrusCoverage::ScheduleTriggerJob do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:source_job) { Factories.job(repository: repository) }
  let(:workflow) { source_job.workflows.last }

  include ActiveSupport::Testing::TimeHelpers

  let(:on_miss) { "schedule" }
  let(:prompt) { "Add tests to improve coverage." }
  let(:direct_jobs) { Job.where(kind: "direct", repository: repository) }
  let(:workspace) { WorkflowWorkspace.path_for(workflow) }

  before do
    FileUtils.mkdir_p(workspace)
    workspace.join(".syrus.yml").write(<<~YAML)
      coverage:
        sources: [{ artifact: coverage/lcov.info, format: lcov }]
        on_miss: #{on_miss}
        schedule_prompt: #{prompt}
    YAML
  end

  after { FileUtils.rm_rf(workspace) }

  it "creates a direct Job with the configured prompt and title" do
    expect {
      described_class.perform_now(workflow.id)
    }.to change { direct_jobs.count }.by(1)

    created = direct_jobs.sole
    expect(created.issue_title).to eq("Improve test coverage")
    expect(created.issue_body).to eq("Add tests to improve coverage.")
    expect(created.user).to eq(user)
  end

  it "tags the created Job with coverage-improvement" do
    described_class.perform_now(workflow.id)

    created = direct_jobs.sole
    expect(created.tags.pluck(:name)).to include("coverage-improvement")
  end

  context "idempotency" do
    it "holds the repository lock across each duplicate check and creation" do
      # SQLite cannot block a second writer on a row lock. Let another
      # trigger win just before acquisition and observe what it publishes
      # before releasing the lock to the waiting trigger.
      competing = false
      published = nil
      allow_any_instance_of(Repository).to receive(:with_lock).and_wrap_original do |original, *args, &block|
        next original.call(*args, &block) unless original.receiver == repository

        unless competing
          competing = true
          described_class.perform_now(workflow.id)
        end
        original.call(*args) do
          block.call.tap do
            published ||= direct_jobs.joins(:tags).where(tags: { name: "coverage-improvement" }).sole
          end
        end
      end

      described_class.perform_now(workflow.id)

      expect(direct_jobs.sole).to eq(published)
    end

    it "does not create a second Job within 24 hours when the first is still open" do
      described_class.perform_now(workflow.id)

      expect {
        described_class.perform_now(workflow.id)
      }.not_to change { direct_jobs.count }
    end

    it "creates a new Job after the existing coverage-improvement Job closes" do
      described_class.perform_now(workflow.id)
      direct_jobs.sole.close_with_reason!("not_needed")

      expect {
        described_class.perform_now(workflow.id)
      }.to change { direct_jobs.count }.by(1)
    end

    it "creates a new Job when the previous coverage-improvement Job is older than 24 hours" do
      travel_to(25.hours.ago) { described_class.perform_now(workflow.id) }

      expect {
        described_class.perform_now(workflow.id)
      }.to change { direct_jobs.count }.by(1)
    end
  end

  context "when schedule_prompt is blank" do
    let(:prompt) { nil }

    it "does nothing" do
      expect {
        described_class.perform_now(workflow.id)
      }.not_to change { direct_jobs.count }
    end
  end

  context "when on_miss is not schedule" do
    let(:on_miss) { "warn" }

    it "does nothing" do
      expect {
        described_class.perform_now(workflow.id)
      }.not_to change { direct_jobs.count }
    end
  end

  context "when no coverage plan is found" do
    before { workspace.join(".syrus.yml").delete }

    it "does nothing" do
      expect {
        described_class.perform_now(workflow.id)
      }.not_to change { direct_jobs.count }
    end
  end

  context "when the workflow does not exist" do
    it "does nothing without raising" do
      expect {
        described_class.perform_now(0)
      }.not_to raise_error
    end
  end
end
