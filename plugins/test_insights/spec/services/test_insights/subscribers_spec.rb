require "rails_helper"

RSpec.describe TestInsights::Subscribers do
  let(:run) { Factories.job_with_run(step_attrs: { kind: "grader" }).initial_run }

  describe ".on_grader_completed" do
    it "skips an empty test report without recording an operational error" do
      path = Pathname.new(Dir.mktmpdir).join("vitest-junit.xml")
      path.write("")
      allow(Syrus::Host::OperationalLogging).to receive(:ingest)

      described_class.on_grader_completed(
        run_id: run.id,
        grader_name: "react-tests-focused",
        junit_output_path: path.to_s,
        format_hint: "xml"
      )

      expect(Syrus::Host::OperationalLogging).not_to have_received(:ingest).with(hash_including(source: "test_insights_subscribers"))
      expect(run.job_logs.pluck(:chunk)).to include("[grader:react-tests-focused] test output is empty - skipping ingestion")
      expect(TestInsights::TestRun.where(run: run)).to be_empty
    ensure
      FileUtils.rm_rf(path&.dirname)
    end
  end
end
