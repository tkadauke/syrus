require "rails_helper"
require_relative "../../support/sccache_helpers"

# End-to-end check that a prepare command still produces an sccache capture now
# that the path runs through a domain event and a plugin subscriber rather than
# a hardcoded call in Steps::Base.
RSpec.describe "build_cache capture during Steps::Prepare" do
  include SccacheHelpers

  let(:job)      { Factories.job_with_run(step_attrs: { kind: "prepare" }) }
  let(:workflow) { job.workflows.first }
  let(:handler)  { Steps::Prepare.new(job.initial_run) }

  before do
    prepare_workspace(workflow) do |path|
      path.join(".syrus.yml").write("prepare:\n  - echo first\n  - echo second\n")
    end
  end

  it "records one artifact entry per prepare command when sccache reports stats" do
    install_sccache(stdout: '{"compile_requests": 3}')

    handler.call

    entries = BuildCache::StatsArtifact.read(workflow.reload)
    expect(entries.pluck("label")).to eq([ "echo first", "echo second" ])
    expect(entries).to all(include("step_kind" => "prepare", "stats" => { "compile_requests" => 3 }))
  end

  it "records nothing when sccache is not installed" do
    install_sccache(status: 127)

    handler.call

    expect(workflow.reload.artifact("sccache_stats")).to be_nil
  end

  it "records nothing when the plugin is disabled" do
    install_sccache(stdout: '{"compile_requests": 3}')
    PluginRecord.find_or_create_by!(name: "build_cache").update!(enabled: false, disableable: true)

    handler.call

    expect(workflow.reload.artifact("sccache_stats")).to be_nil
  end
end
