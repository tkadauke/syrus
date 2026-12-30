require "rails_helper"

# The harness that keeps RuntimeSessions::Operation's background threads from
# outliving their example. See spec/support/runtime_operation_threads.rb.
RSpec.describe Syrus::SpecSupport::RuntimeOperationThreads do
  let(:release) { Queue.new }
  let(:worker) { Thread.new { release.pop } }

  before do
    thread = worker
    allow(RuntimeSessions::Operation).to receive(:background_threads).and_wrap_original do |original|
      original.call + (thread.alive? ? [ thread ] : [])
    end
  end

  after { worker.kill.join }

  it "waits for a background thread that finishes within the bound" do
    # Only let the worker finish once the drain is waiting for it.
    allow(worker).to receive(:join).and_wrap_original do |join, *args|
      release << :finished
      join.call(*args)
    end

    expect { described_class.drain! }.not_to raise_error
    expect(worker).not_to be_alive
    expect(worker.value).to eq(:finished)
  end

  it "stops and reports a background thread the example left blocked" do
    stub_const("#{described_class}::DRAIN_SECONDS", 0)

    expect { described_class.drain! }
      .to raise_error(RuntimeError, /left 1 RuntimeSessions::Operation thread\(s\) running.*release every provider stub/m)
    expect(worker).not_to be_alive
    expect(RuntimeSessions::Operation.background_threads).to be_empty
  end
end
