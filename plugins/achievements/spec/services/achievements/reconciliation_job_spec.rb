require "rails_helper"

RSpec.describe Achievements::ReconciliationJob do
  include ActiveJob::TestHelper

  let(:version) { Achievements::Catalog::RECONCILIATION_VERSION }

  it "enqueues once per activation while enabled and the version is not reconciled" do
    allow(Achievements).to receive(:enabled?).and_return(true)

    expect { described_class.enqueue_if_needed }.to have_enqueued_job(described_class)
  end

  it "does not enqueue while disabled or once the version is completed" do
    allow(Achievements).to receive(:enabled?).and_return(false)
    expect { described_class.enqueue_if_needed }.not_to have_enqueued_job(described_class)

    allow(Achievements).to receive(:enabled?).and_return(true)
    reconciliation = Achievements::Reconciliation.for_version(version)
    expect(reconciliation.claim!).to be(true)
    expect(reconciliation.complete!).to be(true)
    expect { described_class.enqueue_if_needed }.not_to have_enqueued_job(described_class)
  end

  it "is scheduled at boot and on enable by the plugin callbacks" do
    allow(Achievements::ReconciliationJob).to receive(:enqueue_if_needed)

    Achievements::Callbacks.on_enable
    Achievements::Callbacks.on_boot

    expect(Achievements::ReconciliationJob).to have_received(:enqueue_if_needed).twice
  end

  it "never lets a scheduling failure break boot" do
    allow(Achievements::ReconciliationJob).to receive(:enqueue_if_needed).and_raise("queue down")

    expect { Achievements::Callbacks.on_boot }.not_to raise_error
  end

  it "reconciles when performed" do
    allow(Achievements).to receive(:enabled?).and_return(true)
    Factories.job

    described_class.perform_now

    expect(Achievements::Unlock.find_by(definition_key: "honor.genesis")).to have_attributes(award_source: "historical")
  end
end
