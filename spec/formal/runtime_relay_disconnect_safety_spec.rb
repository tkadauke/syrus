require "rails_helper"

# Conformance for RuntimeRelayDisconnectSafety.lean. The old Link and its
# replacement run on separate database connections, matching separate pods.
RSpec.describe "runtime relay disconnect safety", :ci_only do
  self.use_transactional_tests = false

  let(:worker_key) { "relay-reconnect-worker" }
  let(:old_link) { RuntimeRelay::Hub::Link.new(authorized_key: worker_key, transmit: ->(_json) { }) }
  let(:new_link) { RuntimeRelay::Hub::Link.new(authorized_key: worker_key, transmit: ->(_json) { }) }

  after do
    RuntimeRelayCall.delete_all
    RuntimeRelayDaemon.delete_all
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def hello(link)
    link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: worker_key))
  end

  it "leaves the replacement connection's dispatched call open when the old link disconnects" do
    hello(old_link)
    hello(new_link)
    call = RuntimeRelayCall.create!(call_id: "replacement-call", worker_key: worker_key,
      handler_key: "ios", method_name: "tap", deadline_at: 1.minute.from_now)
    dispatched = Queue.new

    run_concurrent_writers([
      lambda do |barrier|
        barrier.wait(:links_ready)
        new_link.pump
        dispatched << true
      end,
      lambda do |barrier|
        barrier.wait(:links_ready)
        dispatched.pop
        old_link.disconnected!
      end
    ])

    expect(call.reload).to have_attributes(
      state: "dispatched",
      connection_id: new_link.connection_id
    )
    expect(RuntimeRelayDaemon.find_by!(worker_key: worker_key).connection_id).to eq(new_link.connection_id)
  end
end
