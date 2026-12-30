require "rails_helper"

RSpec.describe Achievements::ReconciliationJob do
  include ActiveJob::TestHelper

  let(:plugin) { PluginRecord.find_or_create_by!(name: "achievements") }
  let(:version) { Achievements::Catalog::RECONCILIATION_VERSION }

  it "enqueues once per activation while enabled and the version is not reconciled" do
    plugin.update!(enabled: true, disableable: true)

    expect { described_class.enqueue_if_needed }.to have_enqueued_job(described_class)
  end

  it "does not enqueue while disabled or once the version is completed" do
    plugin.update!(enabled: false, disableable: true)
    expect { described_class.enqueue_if_needed }.not_to have_enqueued_job(described_class)

    plugin.update!(enabled: true, disableable: true)
    marker = Achievements::Reconciliation.for_version(version)
    expect(marker.claim!).to be(true)
    expect(marker.complete!).to be(true)
    expect { described_class.enqueue_if_needed }.not_to have_enqueued_job(described_class)
  end

  it "is scheduled at boot and on enable by the plugin callbacks" do
    plugin.update!(enabled: true, disableable: true)

    expect { Achievements::Callbacks.on_enable }.to have_enqueued_job(described_class)
    expect { Achievements::Callbacks.on_boot }.to have_enqueued_job(described_class)
  end

  it "never lets a scheduling failure break boot" do
    plugin.update!(enabled: true, disableable: true)
    allow(described_class.queue_adapter).to receive(:enqueue).and_wrap_original do |enqueue, job|
      raise "queue down" if job.is_a?(described_class)

      enqueue.call(job)
    end
    allow(Rails.logger).to receive(:warn)

    expect { Achievements::Callbacks.on_boot }.not_to raise_error
    expect(Rails.logger).to have_received(:warn).with(a_string_including("queue down")).at_least(:once)
  end

  it "reconciles when performed" do
    plugin.update!(enabled: true, disableable: true)
    Factories.job

    described_class.perform_now

    expect(Achievements::Unlock.find_by(definition_key: "honor.genesis")).to have_attributes(award_source: "historical")
  end
end
