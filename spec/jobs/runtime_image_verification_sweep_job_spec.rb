require "rails_helper"

RSpec.describe RuntimeImageVerificationSweepJob do
  it "uses the current vulnerability database revision for every available image" do
    runner = ->(_argv) { [ JSON.generate("VulnerabilityDB" => { "Version" => "db-2" }), 0 ] }
    allow(RuntimeImages::Verifications::SupplyChainScanner).to receive(:new)
      .and_return(RuntimeImages::Verifications::SupplyChainScanner.new(built_images: nil, runner: runner))
    allow(RuntimeImageVerificationReevaluationJob).to receive(:perform_now)

    described_class.perform_now

    expect(RuntimeImageVerificationReevaluationJob).to have_received(:perform_now).with(database_version: "db-2")
  end

  # Regression: a worker without a downloaded vulnerability database raised a
  # backend exception every sweep.
  it "skips the round, observably, when the scanner has no vulnerability database" do
    runner = ->(_argv) { [ JSON.generate("Version" => "0.76.2"), 0 ] }
    allow(RuntimeImages::Verifications::SupplyChainScanner).to receive(:new)
      .and_return(RuntimeImages::Verifications::SupplyChainScanner.new(built_images: nil, runner: runner))
    allow(RuntimeImageVerificationReevaluationJob).to receive(:perform_now)
    allow(OperationalLogging).to receive(:ingest)

    expect { described_class.perform_now }.not_to raise_error

    expect(RuntimeImageVerificationReevaluationJob).not_to have_received(:perform_now)
    expect(OperationalLogging).to have_received(:ingest).with(
      hash_including(level: "warn", source: "runtime_image_verification_sweep_job",
                     context: { reason: "vulnerability_database_unavailable" })
    )
  end

  it "still raises when the scanner itself fails" do
    runner = ->(_argv) { [ "", 1 ] }
    allow(RuntimeImages::Verifications::SupplyChainScanner).to receive(:new)
      .and_return(RuntimeImages::Verifications::SupplyChainScanner.new(built_images: nil, runner: runner))

    expect { described_class.perform_now }.to raise_error(RuntimeImages::ProviderError)
  end
end
