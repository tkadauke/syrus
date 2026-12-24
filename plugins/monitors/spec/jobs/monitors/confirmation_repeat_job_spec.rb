require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::ConfirmationRepeatJob, :monitors do
  include ActiveJob::TestHelper

  let(:monitor) { create_monitor_with_version }
  let!(:root) { finish_run(monitor, "assertion_failed") }

  def repeats = Monitors::Run.where(repeat_of_run_id: root.id)

  it "queues a repeat of the failed run on the version it ran" do
    clear_enqueued_jobs
    version = monitor.current_version
    newer = monitor.versions.create!(number: 2, definition: definition)
    monitor.update!(current_version: newer)

    expect { described_class.perform_now(root.id) }.to have_enqueued_job(Monitors::ExecuteRunJob)

    repeat = repeats.sole
    expect(repeat).to have_attributes(trigger: "confirmation_repeat", monitor_version_id: version.id, state: "queued")
  end

  it "does nothing once the failure is no longer waiting for repeats" do
    root.update_columns(confirmation_state: "flake")

    described_class.perform_now(root.id)

    expect(repeats).to be_empty
  end

  it "does nothing for a run that is gone or for a disabled monitor" do
    described_class.perform_now(0)
    monitor.update!(enabled: false, disabled_reason: "maintenance")

    described_class.perform_now(root.id)

    expect(repeats).to be_empty
  end

  it "offers the repeat again a few times while a run of the monitor is in flight" do
    Monitors::RunLauncher.new.call(monitor, trigger: "manual")
    clear_enqueued_jobs

    expect { described_class.perform_now(root.id) }.to have_enqueued_job(described_class).with(root.id, 2)
    expect(repeats).to be_empty

    clear_enqueued_jobs
    expect { described_class.perform_now(root.id, described_class::MAX_ATTEMPTS) }.not_to have_enqueued_job(described_class)
  end
end
