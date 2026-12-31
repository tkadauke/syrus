require "rails_helper"

RSpec.describe RetentionSweepJob do
  it "uses the consumed cleanup queue" do
    expect(described_class.queue_name).to eq("cleanup")
    expect(RetentionPolicyPruneJob.queue_name).to eq("cleanup")
  end

  it "fans out one stable-key job for every delete-only definition" do
    definitions = RetentionPolicyRegistry.definitions
    settings = RetentionPolicySetting.for_definitions(definitions)
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    described_class.perform_now

    delete_only = definitions.reject { |definition| settings.fetch(definition.key.to_s).archive_before_delete? }
    expect(delete_only.map(&:key)).to include(:notification, :run_diagnostic)
    delete_only.each do |definition|
      expect(RetentionPolicyPruneJob).to have_been_enqueued.with(definition.key.to_s, false).once
    end
  end

  it "excludes policies whose archive setting is enabled" do
    set_retention_archive(:run_diagnostic, true)
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    described_class.perform_now

    expect(RetentionPolicyPruneJob).to have_been_enqueued.with("notification", false).once
    expect(RetentionPolicyPruneJob).not_to have_been_enqueued.with("run_diagnostic", false)
  end

  it "does not enqueue policies contributed by a disabled plugin" do
    PluginRecord.find_or_create_by!(name: "metrics_dashboard").update!(enabled: false)
    Syrus::PluginRegistry.clear_plugin_record_cache!

    described_class.perform_now

    expect(RetentionPolicyPruneJob).not_to have_been_enqueued.with("metrics_dashboard_sample", false)
  end

  it "still schedules core policies when a plugin policy provider is broken" do
    broken_provider = Class.new do
      include Syrus::Plugin::RetentionPolicy

      def self.name = "BrokenRetentionSweepPlugin::Policy"
      def self.retention_definitions = raise("broken provider")
    end
    Syrus::PluginRegistry.register(experimental: false, requires_syrus: nil,
      name: "broken-retention-sweep-plugin",
      version: "1.0.0",
      default_enabled: true,
      disableable: true,
      provides: { retention_policy: broken_provider }
    )
    allow(Rails.logger).to receive(:error)
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear

    described_class.perform_now

    expect(RetentionPolicyPruneJob).to have_been_enqueued.with("notification", false).once
  end
end
