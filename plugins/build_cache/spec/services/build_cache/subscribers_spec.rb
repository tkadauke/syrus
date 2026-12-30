require "rails_helper"
require_relative "../../support/sccache_helpers"

RSpec.describe BuildCache::Subscribers do
  include SccacheHelpers

  let(:job) { Factories.job }
  let(:workflow) { job.workflows.first }
  let(:run) { job.initial_run }

  def event(overrides = {})
    Syrus::DomainEvent.new(
      name: "step.command.completed",
      payload: {
        run_id: run.id, workflow_id: workflow.id, job_id: job.id,
        step_kind: "grader", label: "rspec",
        workspace_path: @cache_dir.to_s, env: { "PATH" => ENV.fetch("PATH") }
      }.merge(overrides)
    )
  end

  it "records a capture as a workflow artifact" do
    install_sccache(stdout: '{"cache_hits": 4}')

    described_class.on_command_completed(event)

    expect(BuildCache::StatsArtifact.read(workflow.reload)).to include(
      a_hash_including("run_id" => run.id, "step_kind" => "grader", "stats" => { "cache_hits" => 4 })
    )
  end

  it "records nothing when sccache is unavailable" do
    install_sccache(status: 127)

    described_class.on_command_completed(event)

    expect(BuildCache::StatsArtifact.read(workflow.reload)).to eq([])
  end

  it "captures typed Xcode metrics even when sccache is unavailable" do
    Dir.mktmpdir do |dir|
      path = Pathname(dir).join("build/syrus/ios-compilation-cache.log")
      path.dirname.mkpath
      path.write("remark: compilation cache hit for SDK module UIKit\nremark: compilation cache miss for Sources/App.swift\n")
      install_sccache(status: 127)

      described_class.on_command_completed(event(workspace_path: dir))

      artifact = workflow.reload.artifact("xcode_compilation_cache_metrics").last
      expect(artifact["source_path"]).to eq("build/syrus/ios-compilation-cache.log")
      expect(artifact.dig("metrics", "project", "misses")).to eq(1)
      expect(artifact.dig("metrics", "sdk_module", "hits")).to eq(1)
    end
  end

  it "ignores an event whose run has gone away" do
    install_sccache(stdout: '{"cache_hits": 4}')
    described_class.on_command_completed(event(run_id: 0))

    expect(BuildCache::StatsArtifact.read(workflow.reload)).to be_empty
  end

  it "is reached through the inline event published by a step" do
    install_sccache(stdout: '{"cache_hits": 9}')

    Syrus::Host::Events.publish(
      "step.command.completed",
      run_id: run.id, workflow_id: workflow.id, job_id: job.id,
      step_kind: "prepare", label: "bundle install",
      workspace_path: @cache_dir.to_s, env: { "PATH" => ENV.fetch("PATH") }
    )

    expect(BuildCache::StatsArtifact.read(workflow.reload)).to include(
      a_hash_including("run_id" => run.id, "step_kind" => "prepare", "stats" => { "cache_hits" => 9 })
    )
  end
end
