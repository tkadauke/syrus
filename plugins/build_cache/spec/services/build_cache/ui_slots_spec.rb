require "rails_helper"

RSpec.describe BuildCache::UiSlots do
  include ActiveSupport::Testing::TimeHelpers

  let(:job) { Factories.job_with_run }

  it "contributes nothing when the Job has no capture" do
    expect(described_class.ui_slots(slot: "job.detail", context: { job: job })).to eq([])
  end

  it "contributes nothing to other slots" do
    expect(described_class.ui_slots(slot: "repository.detail", context: { job: job })).to eq([])
  end

  it "carries the latest capture as panel props" do
    workflow = job.workflows.first
    BuildCache::StatsArtifact.record!(
      workflow, run: job.initial_run, step_kind: "grader", label: "rspec",
      stats: { "stats" => { "cache_hits" => 3, "cache_misses" => 1 } }
    )

    panels = described_class.ui_slots(slot: "job.detail", context: { job: job.reload })
    panel = panels.select { |entry| entry[:component] == "build_cache/SccacheCard" }.sole

    expect(panel.dig(:props, :sccache, :summary)).to include(hits: 3, misses: 1)
    expect(panel.dig(:props, :sccache, :workflow_id)).to eq(workflow.id)
  end

  it "prefers the freshest capture across workflows, not the newest workflow" do
    older = job.workflows.first
    newer = WorkUnits::Launcher.instantiate(kind: "retry", job: job)
    retry_run = Factories.run(job:, step: newer.steps.first, trigger_kind: newer.trigger_kind, state: "running")
    travel_to(1.minute.ago) do
      BuildCache::StatsArtifact.record!(newer, run: retry_run, step_kind: "grader", label: "early", stats: { "b" => 2 })
    end
    BuildCache::StatsArtifact.record!(older, run: job.initial_run, step_kind: "grader", label: "late", stats: { "a" => 1 })

    panels = described_class.ui_slots(slot: "job.detail", context: { job: job.reload })
    panel = panels.select { |entry| entry[:component] == "build_cache/SccacheCard" }.sole

    expect(panel.dig(:props, :sccache, :workflow_id)).to eq(older.id)
  end
end
