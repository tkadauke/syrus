require "rails_helper"

RSpec.describe WorkerTimeline::Engine do
  it "is registered disabled by default for the standard bundled-plugin test setup" do
    manifest = Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "worker_timeline" }

    expect(manifest).to be_present
    expect(manifest.default_enabled?).to be(false)
    expect(manifest.enabled?).to be(false)
    expect(manifest.metadata[:frontend]).to include(
      routes: include("worker_timeline/WorkerTimeline" => "app/frontend/routes/WorkerTimeline.tsx"),
      i18n: include("app/frontend/i18n/locales/*/worker_timeline.json")
    )
  end

  it "registers the Worker Timeline sidebar page provider even before the plugin is enabled" do
    expect(surface_implementations(:sidebar_pages)).not_to include(WorkerTimeline::SidebarPages)

    PluginRecord.find_by!(name: "worker_timeline").update!(enabled: true)

    expect(surface_implementations(:sidebar_pages)).to include(WorkerTimeline::SidebarPages)
  end

  it "registers the Worker Timeline filter subject while the plugin is enabled" do
    PluginRecord.find_by!(name: "worker_timeline").update!(enabled: true)

    subject = Filters.subject(:worker_timeline)

    expect(subject.model).to eq(Workflow)
    expect(subject.chips).to eq(WorkerTimeline::FILTER_CHIPS)
    expect(subject.chip_class("repository_id")).to eq(Filters::Chips::WorkerTimeline::RepositoryId)
  end

  it "retires the filter subject when the plugin is disabled" do
    PluginRecord.find_by!(name: "worker_timeline").update!(enabled: true)
    expect(Filters.subjects).to have_key(:worker_timeline)

    PluginRecord.find_by!(name: "worker_timeline").update!(enabled: false)

    expect(Filters.subjects).not_to have_key(:worker_timeline)
  end

  describe ".enabled?" do
    it "is false when the plugin record is not enabled" do
      expect(WorkerTimeline.enabled?).to be(false)
    end

    it "is true once the plugin record is enabled" do
      PluginRecord.find_by!(name: "worker_timeline").update!(enabled: true)

      expect(WorkerTimeline.enabled?).to be(true)
    end
  end
end
