require "rails_helper"

# The harness that keeps RuntimeSessions::Operation's background threads from
# outliving their example. See spec/support/runtime_operation_threads.rb.
RSpec.describe Syrus::SpecSupport::RuntimeOperationThreads do
  let(:operation) { RuntimeSessions::Operation.new(session: nil, kind: :startup) }

  it "waits for a background thread that finishes within the bound" do
    thread = operation.send(:background) { sleep 0.05 }

    expect { described_class.drain! }.not_to raise_error
    expect(thread).not_to be_alive
  end

  it "stops and reports a background thread the example left blocked" do
    stub_const("#{described_class}::DRAIN_SECONDS", 0.05)
    never_released = Queue.new
    thread = operation.send(:background) { never_released.pop }

    expect { described_class.drain! }
      .to raise_error(/left 1 RuntimeSessions::Operation thread\(s\) running.*release every provider stub/m)
    expect(thread).not_to be_alive
    expect(RuntimeSessions::Operation.background_threads).to be_empty
  end
end
