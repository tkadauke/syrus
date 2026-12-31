require "rails_helper"
require_relative "../../support/sccache_helpers"

RSpec.describe "build_cache capture during Steps::Grader", :ci_only do
  include SccacheHelpers

  let(:job) do
    Factories.job_with_run(
      step_attrs: { kind: "grader", details: {
        "name" => "tests", "command" => "ruby -e 'puts \"durable output\"'", "required" => true, "timeout_minutes" => 1
      } },
      run_attrs: { state: "running" }
    )
  end
  let(:workflow) { job.workflows.first }
  let(:handler) { Steps::Grader.new(job.initial_run) }

  before { prepare_workspace(workflow) }

  describe "sccache stats capture" do
    it "records a workflow artifact entry named after the grader when sccache reports stats" do
      install_sccache(stdout: '{"compile_requests": 5}')

      handler.call

      entries = BuildCache::StatsArtifact.read(workflow.reload)
      expect(entries).to contain_exactly(include("step_kind" => "grader", "label" => "tests", "stats" => { "compile_requests" => 5 }))
    end

    it "does not record an artifact when sccache isn't installed" do
      install_sccache(status: 127)

      handler.call

      expect(workflow.reload.artifact("sccache_stats")).to be_nil
    end
  end
end
