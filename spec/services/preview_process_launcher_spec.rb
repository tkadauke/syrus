require "rails_helper"

RSpec.describe PreviewProcessLauncher do
  describe "#prepare!" do
    # Regression: the launcher re-raised a failed preparation as a bare
    # LaunchError, dropping the command, exit status and output tail, so a
    # visual review whose seed failed could say only "preview seed failed".
    it "keeps the failed command's evidence on the LaunchError" do
      details = {
        "reason" => "preview_seed_failed",
        "phase" => "seed",
        "command" => "bin/rails db:prepare db:seed",
        "exit_status" => 1,
        "timed_out" => false,
        "output_tail" => "table \"users\" already exists"
      }
      preparation = instance_double(PreviewPreparation)
      allow(PreviewPreparation).to receive(:new).and_return(preparation)
      allow(preparation).to receive(:call).and_raise(
        PreviewPreparation::Error.new("preview seed failed (exit 1): bin/rails db:prepare db:seed", details: details)
      )

      expect { described_class.new("/tmp/workspace").prepare! }
        .to raise_error(described_class::LaunchError, "preview seed failed (exit 1): bin/rails db:prepare db:seed") { |error|
          expect(error.details).to eq(details)
        }
    end

    it "passes the Run it was given to the preparation, so its processes are attributed to it" do
      run = instance_double(Run, workflow: nil)
      preparation = instance_double(PreviewPreparation, call: {})
      allow(PreviewPreparation).to receive(:new).and_return(preparation)

      described_class.new("/tmp/workspace", run: run).prepare!

      expect(PreviewPreparation).to have_received(:new).with("/tmp/workspace", hash_including(run: run))
    end
  end

  it "defaults LaunchError details to empty for launch failures that are not commands" do
    expect(described_class::LaunchError.new("no preview command configured").details).to eq({})
  end
end
