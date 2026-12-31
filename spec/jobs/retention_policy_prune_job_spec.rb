require "rails_helper"

RSpec.describe RetentionPolicyPruneJob do
  it "deletes only eligible rows for a registered policy" do
    user = Factories.user
    old = Notification.create!(user:, kind: "job_failed", body: "Old", created_at: 31.days.ago)
    fresh = Notification.create!(user:, kind: "job_failed", body: "Fresh", created_at: 1.day.ago)

    described_class.perform_now("notification")

    expect(Notification.exists?(old.id)).to be(false)
    expect(Notification.exists?(fresh.id)).to be(true)
  end

  it "is a no-op for infinite retention" do
    set_retention(:notification, 0)
    old = Notification.create!(user: Factories.user, kind: "job_failed", body: "Old", created_at: 10.years.ago)

    described_class.perform_now("notification")

    expect(Notification.exists?(old.id)).to be(true)
  end

  it "archives an enabled archivable policy before deleting" do
    set_retention_archive(:run_diagnostic, true)
    old = RunDiagnostic.create!(run: Factories.run, error_class: "Error")
    old.update_columns(created_at: 31.days.ago)

    expect { described_class.perform_now("run_diagnostic") }.to change(RetentionArchive, :count).by(1)
    expect(RetentionArchive.last).to have_attributes(retention_key: "run_diagnostic", row_count: 1)
    expect(RunDiagnostic.exists?(old.id)).to be(false)
  end

  it "re-enqueues only the capped policy when eligible rows remain" do
    stub_const("RetentionPruner::DEFAULT_BATCH_SIZE", 1)
    stub_const("RetentionPruner::DEFAULT_MAX_BATCHES", 1)
    user = Factories.user
    2.times { Notification.create!(user:, kind: "job_failed", body: "Old", created_at: 31.days.ago) }

    expect { described_class.perform_now("notification") }
      .to have_enqueued_job(described_class).with("notification").once
  end

  it "keeps the originating archive cadence on backlog continuations" do
    stub_const("RetentionPruner::DEFAULT_BATCH_SIZE", 1)
    stub_const("RetentionPruner::DEFAULT_MAX_BATCHES", 1)
    set_retention_archive(:run_diagnostic, true)
    2.times { RunDiagnostic.create!(run: Factories.run, error_class: "Error", created_at: 31.days.ago) }

    expect { described_class.perform_now("run_diagnostic", true) }
      .to have_enqueued_job(described_class).with("run_diagnostic", true).once
  end

  it "stops a frequent-sweep job when archiving was enabled while it was queued" do
    set_retention_archive(:run_diagnostic, true)
    old = RunDiagnostic.create!(run: Factories.run, error_class: "Error", created_at: 31.days.ago)

    expect(described_class.perform_now("run_diagnostic", false)).to eq(0)
    expect(RunDiagnostic.exists?(old.id)).to be(true)
    expect(RetentionArchive.where(retention_key: "run_diagnostic")).to be_empty
  end

  it "stops a daily-sweep job when archiving was disabled while it was queued" do
    set_retention_archive(:run_diagnostic, false)
    old = RunDiagnostic.create!(run: Factories.run, error_class: "Error", created_at: 31.days.ago)

    expect(described_class.perform_now("run_diagnostic", true)).to eq(0)
    expect(RunDiagnostic.exists?(old.id)).to be(true)
    expect(RetentionArchive.where(retention_key: "run_diagnostic")).to be_empty
  end

  it "deduplicates overlap by retention key while allowing different keys" do
    expect(described_class.concurrency_key.call("notification")).to eq("retention:notification")
    expect(described_class.concurrency_key.call("run_diagnostic")).to eq("retention:run_diagnostic")
  end

  it "emits standardized count, duration, backlog, and failure telemetry" do
    described_class.perform_now("notification")
    success_metrics = Syrus::Metrics.render

    expect(success_metrics).to include('syrus_retention_rows_pruned_total{retention_key="notification"}')
    expect(success_metrics).to include('syrus_retention_prune_duration_seconds_count{retention_key="notification"}')
    expect(success_metrics).to include('syrus_retention_prune_backlog{retention_key="notification"} 0')
    expect(success_metrics).to include('syrus_retention_prune_last_success_timestamp_seconds{retention_key="notification"}')

    error = ActiveRecord::StatementInvalid.new("broken policy")
    allow(Notification).to receive(RetentionPolicyRegistry.fetch(:notification).scope_name).and_raise(error)
    failure_series = /^syrus_retention_prune_failures_total\{retention_key="notification"\} (\d+)$/
    expect { described_class.perform_now("notification") }
      .to raise_error(error).and change { Syrus::Metrics.render[failure_series, 1].to_i }.by(1)
  end

  it "no-ops when a queued plugin policy becomes inactive before execution" do
    plugin = PluginRecord.find_or_create_by!(name: "metrics_dashboard")
    plugin.update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    expect(RetentionPolicyRegistry.find("metrics_dashboard_sample")).to be_present
    described_class.perform_later("metrics_dashboard_sample")

    plugin.update!(enabled: false)
    Syrus::PluginRegistry.clear_plugin_record_cache!

    result = described_class.perform_now("metrics_dashboard_sample")

    expect(result).to eq(0)
    expect(Syrus::Metrics.render).to include(
      'syrus_retention_prune_backlog{retention_key="metrics_dashboard_sample"} 0'
    )
  end

  it "propagates one policy failure without consuming another policy's job" do
    error = ActiveRecord::StatementInvalid.new("broken policy")
    allow(Notification).to receive(RetentionPolicyRegistry.fetch(:notification).scope_name).and_raise(error)
    expect { described_class.perform_now("notification") }.to raise_error(error)
    expect { described_class.perform_now("run_resource_summary") }.not_to raise_error
  end
end
