require "rails_helper"

RSpec.describe RunJob, "tolerating a duplicate RunDiagnostic" do
  let(:job) { Factories.job }
  let(:run) { job.initial_run }

  let(:run_job) do
    described_class.new.tap { |instance| instance.instance_variable_set(:@run, run) }
  end

  def fail_once_with(error)
    calls = 0
    allow(run).to receive(:fail!) do
      calls += 1
      raise error if calls == 1
    end
    allow(run).to receive(:save!)
    allow(run).to receive(:restore_attributes)
    allow(run_job).to receive(:log)
    -> { calls }
  end

  it "retries once when the Run's diagnostic already exists" do
    RunDiagnostic.create!(run: run, error_class: "RuntimeError")
    calls = fail_once_with(ActiveRecord::RecordNotUnique.new("duplicate key"))

    run_job.send(:fail_run_tolerating_duplicate_diagnostic!)

    expect(calls.call).to eq(2)
  end

  it "re-raises a unique violation whose message names run_diagnostics when no diagnostic exists" do
    fail_once_with(ActiveRecord::RecordNotUnique.new("UNIQUE constraint failed: run_diagnostics.run_id"))

    expect { run_job.send(:fail_run_tolerating_duplicate_diagnostic!) }
      .to raise_error(ActiveRecord::RecordNotUnique)
  end
end
