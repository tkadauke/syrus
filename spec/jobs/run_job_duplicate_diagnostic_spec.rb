require "rails_helper"

RSpec.describe RunJob, "tolerating a duplicate RunDiagnostic" do
  let_it_be(:job) { Factories.job }
  let(:run) { job.initial_run }

  let(:failure) { Steps::Base::StepFailed.new("step failed") }

  before do
    error = failure
    handler = Class.new(Steps::Base) { define_method(:call) { raise error } }
    allow(Steps).to receive(:handler_for).and_call_original
    allow(Steps).to receive(:handler_for).with(run.step.kind).and_return(handler)
  end

  def fail_once_with(error)
    injected = false
    allow_any_instance_of(Run).to receive(:fail!).and_wrap_original do |original, *args|
      if original.receiver == run && !injected
        injected = true
        raise error
      end

      original.call(*args)
    end
    -> { injected }
  end

  it "retries once when the Run's diagnostic already exists" do
    injected = fail_once_with(ActiveRecord::RecordNotUnique.new("duplicate key"))

    expect { described_class.perform_now(run.id) }.to raise_error(failure)

    expect(injected.call).to be(true)
    expect(run.reload).to be_failed
    expect(run.step.reload).to be_failed
    expect(RunDiagnostic.where(run: run).sole.error_class).to eq(failure.class.name)
  end

  it "re-raises a unique violation whose message names run_diagnostics when no diagnostic exists" do
    allow(CaptureRunDiagnostic).to receive(:capture).and_return(nil)
    violation = ActiveRecord::RecordNotUnique.new("UNIQUE constraint failed: run_diagnostics.run_id")
    fail_once_with(violation)

    expect { described_class.perform_now(run.id) }.to raise_error(violation)
    expect(RunDiagnostic.where(run: run)).to be_empty
  end
end
