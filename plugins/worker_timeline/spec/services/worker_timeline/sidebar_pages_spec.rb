require "rails_helper"

RSpec.describe WorkerTimeline::SidebarPages do
  # The very first User created in an example is auto-promoted to admin
  # (User#promote_first_user_to_admin), regardless of an explicit
  # `admin: false`. Burn that slot up front so `member` below reliably stays
  # non-admin.
  let_it_be(:seed_user) { Factories.user(admin: true) }
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:member) { Factories.user(admin: false) }

  def enable_plugin!
    PluginRecord.find_by!(name: "worker_timeline").update!(enabled: true)
  end

  it "is empty when the plugin is disabled" do
    Current.api_user = admin

    expect(described_class.sidebar_pages).to eq([])
  end

  it "is empty for a non-admin even when the plugin is enabled" do
    enable_plugin!
    Current.api_user = member

    expect(described_class.sidebar_pages).to eq([])
  end

  it "is empty when there is no current user" do
    enable_plugin!

    expect(described_class.sidebar_pages).to eq([])
  end

  it "declares the Worker Timeline sidebar page for an admin once fully enabled" do
    enable_plugin!
    Current.api_user = admin

    expect(described_class.sidebar_pages).to include(
      include(
        id: "worker_timeline.macro",
        label: "Worker Timeline",
        label_key: "worker_timeline:nav_worker_timeline",
        path: "/worker_timeline",
        paths: include("/worker_timeline", "/worker_timeline/workflow"),
        component: "worker_timeline/WorkerTimeline",
        icon: "timeline",
        smart_folder_api_path: "/api/v1/app/admin/worker_timeline/macro",
        smart_folder_subject: "worker_timeline"
      )
    )
  end
end
