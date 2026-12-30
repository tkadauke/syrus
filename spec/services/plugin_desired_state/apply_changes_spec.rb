require "rails_helper"

RSpec.describe PluginDesiredState::ApplyChanges do
  it "marks the desired revision pending and requests a graceful restart" do
    state = PluginDesiredState.current
    state.update!(revision: 4)
    actor = Factories.user
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    InstanceVersion.create!(hostname: "web-a", role: "web", version: "sha", started_at: Time.current,
      last_heartbeat_at: Time.current)

    described_class.new(actor:).call

    expect(AdminAction.where(user: actor, action: "restart").sole.params).to include(
      "component" => "all", "force" => true, "source" => "plugin_apply"
    )
    %w[web worker preview].each do |role|
      expect(Rails.cache.read("syrus:restart_#{role}")).to be_present
    end
    expect(state.reload).to have_attributes(apply_revision: 4, apply_processes: [ { "hostname" => "web-a", "role" => "web" } ])
    expect(state.apply_requested_at).to be_present
  end
end
