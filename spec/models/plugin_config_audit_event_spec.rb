require "rails_helper"

RSpec.describe PluginConfigAuditEvent do
  def create_event(**attrs)
    described_class.create!({ plugin_name: "ios", source: "ui", changed_keys: [ "apple_team_id" ],
                              old_values: { "apple_team_id" => nil }, new_values: { "apple_team_id" => "ABC" } }.merge(attrs))
  end

  it "keeps recorded evidence immutable" do
    event = create_event(actor_label: "Ada")

    expect { event.update!(actor_label: "someone-else") }
      .to raise_error(ActiveRecord::ReadOnlyRecord, /immutable/)
    expect(event.reload).to have_attributes(actor_label: "Ada", new_values: { "apple_team_id" => "ABC" })
  end

  it "requires a plugin name and a known source" do
    expect(described_class.new(plugin_name: "", source: "ui")).not_to be_valid
    expect(described_class.new(plugin_name: "ios", source: "cli")).not_to be_valid
  end

  it "prunes only events older than the configured retention" do
    old = create_event(occurred_at: 400.days.ago)
    fresh = create_event

    expect(described_class.prunable).to contain_exactly(old)
    expect(described_class.prunable).not_to include(fresh)
    expect(RetentionPolicyRegistry.fetch(:plugin_config_audit_event).setting_key).to eq(:plugin_config_audit_event_retention_days)
  end
end
