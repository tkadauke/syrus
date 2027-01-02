require "rails_helper"

RSpec.describe SyrusCoverage::UiSlots do
  let(:job) { Factories.job }
  let(:workflow) { job.workflows.first }

  it "contributes nothing to the job slot when no workflow has a coverage artifact" do
    expect(described_class.ui_slots(slot: "job.detail", context: { job: job })).to eq([])
  end

  it "contributes the card with a trimmed artifact once coverage was recorded" do
    SyrusCoverage::Artifact.write!(workflow, { "summary" => { "lines_pct" => 90.0 }, "diff_annotations" => { "a.rb" => {} }, "pr_comment_body" => "x" })

    panel = described_class.ui_slots(slot: "job.detail", context: { job: job.reload }).sole

    expect(panel[:component]).to eq("syrus_coverage/CoverageCard")
    expect(panel.dig(:props, :coverage)).to eq("summary" => { "lines_pct" => 90.0 })
  end

  it "keeps the report but disables line highlighting after the map is purged" do
    SyrusCoverage::Artifact.write!(workflow, { "hit_map_attached" => true })
    SyrusCoverage::HitMap.store!(workflow, { "a.rb" => { "1" => 0 } })
    before = described_class.job_panels(job.reload).sole.fetch(:props)
    expect(before.dig(:coverage, "hit_map_attached")).to be(true)

    SyrusCoverage::HitMap.purge_for!(workflow)
    after = described_class.job_panels(job.reload).sole.fetch(:props)
    expect(after.dig(:coverage, "hit_map_attached")).to be(false)
    expect(after[:revision]).not_to eq(before[:revision])
  end

  it "contributes the trend sparkline to the repository page" do
    panel = described_class.ui_slots(slot: "repository.detail", context: { repository: job.repository }).sole

    expect(panel[:component]).to eq("syrus_coverage/CoverageSparkline")
  end

  it "contributes nothing to other slots" do
    expect(described_class.ui_slots(slot: "dashboard.jobs.notice", context: { job: job })).to eq([])
  end
end
