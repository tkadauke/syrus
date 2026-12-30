require "rails_helper"

RSpec.describe "runtime relay call safety", :ci_only do
  self.use_transactional_tests = false

  let(:worker_key) { "relay-safety-worker" }
  let(:sent) { Queue.new }
  let(:link) do
    RuntimeRelay::Hub::Link.new(authorized_key: worker_key,
      transmit: ->(json) { sent << JSON.parse(json) })
  end

  after do
    RuntimeRelayCall.delete_all
    RuntimeRelayDaemon.delete_all
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def hello
    link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: worker_key))
    sent.pop
  end

  def create_call(id: "racing-call", state: "pending", worker: worker_key, error: nil)
    RuntimeRelayCall.create!(call_id: id, worker_key: worker, handler_key: "ios",
      method_name: "tap", state:, error:, deadline_at: 1.minute.from_now)
  end

  it "dispatches and settles once when claim, caller expiry, and response interleave" do
    hello
    call = create_call
    # The public link serializes pump and receive with the same mutex. Race
    # the database transitions after each writer has selected this call.
    active_barrier = nil
    allow(RuntimeRelayCall).to receive(:where).and_wrap_original do |original, *args|
      relation = original.call(*args)
      predicate = args.first
      if active_barrier && predicate.is_a?(Hash) && predicate[:id] == call.id && predicate.key?(:state)
        active_barrier.wait(:writers_selected_the_call)
      end
      relation
    end

    writers = [
      ->(barrier) { active_barrier = barrier; link.send(:dispatch_pending) },
      ->(barrier) do
        active_barrier = barrier
        RuntimeRelayCall.where(id: call.id, state: %w[pending dispatched])
          .update_all(state: "expired", completed_at: Time.current)
      end,
      ->(barrier) do
        active_barrier = barrier
        link.send(:complete_call, "id" => call.call_id, "ok" => true, "result" => { "done" => true })
      end
    ]

    run_concurrent_writers(writers, timeout: 60, barrier_timeout: 60)
    active_barrier = nil

    settled = call.reload
    expect(settled.state).to be_in(%w[completed expired])
    expect(settled.completed_at).to be_present
    requests = []
    requests << sent.pop until sent.empty?
    expect(requests.count { |frame| frame["t"] == "request" }).to be <= 1

    first_terminal = settled.attributes.slice("state", "result", "error", "completed_at")
    link.receive(RuntimeRelay::Protocol.encode(:rpc, :response, id: call.call_id, ok: false,
      error: { code: "late", message: "late response" }))
    link.pump
    expect(call.reload.attributes.slice("state", "result", "error", "completed_at")).to eq(first_terminal)
  end

  it "never settles an identically identified call owned by another worker" do
    hello
    foreign = create_call(id: "shared-id", state: "dispatched", worker: "other-worker")

    link.receive(RuntimeRelay::Protocol.encode(:rpc, :response, id: foreign.call_id, ok: true, result: { secret: true }))

    expect(foreign.reload).to have_attributes(state: "dispatched", result: nil)
  end

  JSON.parse(Rails.root.join("spec/fixtures/formal/runtime_relay_result_errors.json").read).each do |fixture|
    it "maps #{fixture.fetch('state')} with #{fixture['error']&.fetch('code', 'no code')} to #{fixture.fetch('exception')}" do
      hello
      allow(RuntimeRelay::Hub).to receive(:wake).and_call_original
      allow(RuntimeRelay::Hub).to receive(:wake).with(worker_key) do
        RuntimeRelayCall.for_worker(worker_key).open_calls.sole.update!(
          state: fixture.fetch("state"), error: fixture["error"], completed_at: Time.current
        )
      end
      relay = RuntimeRelay::WorkerRelay.new(worker_key)
      exception = fixture.fetch("exception").constantize

      expect { relay.call("ios", "tap") }.to raise_error(exception) do |error|
        # Remote diagnostics must survive the round trip verbatim.
        expect(error.message).to include(fixture.dig("error", "message")) if fixture["error"]
        expect(error.code).to eq(fixture["code"]) if fixture["code"]
        expect(error.retryable).to eq(fixture["retryable"]) if fixture.key?("retryable")
      end
    end
  end
end
