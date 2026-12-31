require "rails_helper"

RSpec.describe SyrusCoverage::OnMiss do
  include ActiveJob::TestHelper

  before { clear_enqueued_jobs }
  after { clear_enqueued_jobs }

  describe ".for" do
    def apply(policy)
      described_class.for(policy).call(workflow: workflow, on_miss: policy, message: "coverage too low", log: log)
    end

    it "blocks or schedules according to the configured policy" do
      expect { apply("block") }.to raise_error(Steps::Base::StepFailed)
      expect { apply("schedule") }.to have_enqueued_job(SyrusCoverage::ScheduleTriggerJob).with(workflow.id)
    end

    it "only warns for warn, unrecognized and blank policies" do
      [ "warn", "bogus", nil ].each do |policy|
        logged.clear
        expect { apply(policy) }.not_to have_enqueued_job(SyrusCoverage::ScheduleTriggerJob)
        expect(logged).not_to be_empty
      end
    end
  end

  let_it_be(:job) { Factories.job }
  let(:workflow) { job.workflows.last }
  let(:logged) { [] }
  let(:log) { ->(chunk) { logged << chunk } }

  describe SyrusCoverage::OnMiss::Block do
    it "logs and raises Steps::Base::StepFailed with the given message" do
      message = "missed threshold for #{workflow.slug}"
      expect {
        subject.call(workflow: workflow, on_miss: "block", message: message, log: log)
      }.to raise_error(Steps::Base::StepFailed) { |error| expect(error.message).to eq(message) }

      expect(logged).to include("[coverage_analyze] threshold miss — failing step")
    end
  end

  describe SyrusCoverage::OnMiss::Schedule do
    it "enqueues SyrusCoverage::ScheduleTriggerJob and logs without raising" do
      expect {
        subject.call(workflow: workflow, on_miss: "schedule", message: "coverage too low", log: log)
      }.not_to raise_error

      expect(SyrusCoverage::ScheduleTriggerJob).to have_been_enqueued.with(workflow.id)
      expect(logged).to include("[coverage_analyze] threshold miss — scheduled coverage fix job")
    end
  end

  describe SyrusCoverage::OnMiss::Warn do
    it "only logs a warning" do
      subject.call(workflow: workflow, on_miss: "warn", message: "coverage too low", log: log)

      expect(logged).to include("[coverage_analyze] threshold miss — warning only (on_miss: warn)")
    end
  end
end
