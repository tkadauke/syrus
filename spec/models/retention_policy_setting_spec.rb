require "rails_helper"

RSpec.describe RetentionPolicySetting do
  let(:definition) { RetentionPolicyRegistry.fetch(:notification) }

  it "uses the registry default without creating a row" do
    expect(definition.retention_value).to eq(30)
    expect(described_class.find_by(retention_key: "notification")).to be_nil
  end

  it "resolves persisted and default settings for many definitions without per-policy queries" do
    run_diagnostic = RetentionPolicyRegistry.fetch(:run_diagnostic)
    described_class.write!(run_diagnostic, archive_before_delete: true)
    queries = []
    capture = lambda do |event|
      sql = event.payload[:sql]
      queries << sql if sql.match?(/SELECT .*retention_policy_settings/i)
    end

    settings = nil
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      described_class.for_definitions([ run_diagnostic ])
      baseline = queries.size
      expect(baseline).to be_positive
      queries.clear
      settings = described_class.for_definitions(RetentionPolicyRegistry::CORE_DEFINITIONS)
      expect(queries.size).to eq(baseline)
    end

    expect(settings.fetch("notification")).to be_new_record
    expect(settings.fetch("notification").archive_before_delete).to be_nil
    expect(settings.fetch("run_diagnostic").archive_before_delete?).to be(true)
  end

  it "stores finite durations as canonical seconds and infinite retention as nil" do
    described_class.write!(definition, retention_value: 12)
    expect(described_class.find_by!(retention_key: "notification").retention_seconds).to eq(12.days.to_i)

    described_class.write!(definition, retention_value: 0)
    expect(described_class.find_by!(retention_key: "notification").retention_seconds).to be_nil
    expect(definition.retention_value).to eq(0)
  end

  it "keeps archive state nil for a policy that does not support archiving" do
    described_class.write!(definition, retention_value: 10, archive_before_delete: true)

    expect(definition.setting.archive_before_delete).to be_nil
  end

  it "allows an inert row whose plugin policy is no longer registered" do
    row = described_class.create!(retention_key: "removed_plugin_policy", retention_seconds: 1.day.to_i)

    expect(row.reload.retention_seconds).to eq(1.day.to_i)
  end
end
