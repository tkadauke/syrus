require "rails_helper"

RSpec.describe RuntimeRelayCallPruneJob do
  def relay_call(call_id, state:, completed_at: nil, session_ref: nil)
    RuntimeRelayCall.create!(
      call_id:, worker_key: "worker-1", session_ref:, handler_key: "ios", method_name: "build",
      state:, deadline_at: 1.hour.from_now, completed_at:
    )
  end

  it "prunes only old terminal calls in bounded batches" do
    old = 25.hours.ago
    prunable = RuntimeRelayCall::TERMINAL_STATES.map.with_index do |state, index|
      relay_call("old-#{index}", state:, completed_at: old)
    end
    fresh = relay_call("fresh", state: "completed", completed_at: 23.hours.ago)
    pending = relay_call("pending", state: "pending", completed_at: old)
    dispatched = relay_call("dispatched", state: "dispatched", completed_at: old)

    # Observe actual deletes so an unbounded sweep cannot masquerade as batching.
    batch_size = 2
    deletions = []
    observe = lambda do |*args|
      payload = args.last
      deletions << payload[:affected_rows] if payload[:sql].match?(/DELETE FROM .*runtime_relay_calls/i)
    end
    ActiveSupport::Notifications.subscribed(observe, "sql.active_record") do
      described_class.perform_now(batch_size: batch_size, before: 24.hours.ago)
    end

    expect(deletions).to all(be <= batch_size)
    expect(deletions.sum).to eq(prunable.size)
    expect(RuntimeRelayCall.where(id: prunable.map(&:id))).to be_empty
    expect(RuntimeRelayCall.where(id: [ fresh.id, pending.id, dispatched.id ])).to contain_exactly(fresh, pending, dispatched)
  end

  it "never prunes a live call even when its completion timestamp is old" do
    live = %w[pending dispatched].map.with_index do |state, index|
      relay_call("live-#{index}", state:, completed_at: 2.days.ago)
    end

    described_class.perform_now(before: 1.day.ago)

    expect(RuntimeRelayCall.where(id: live.map(&:id))).to match_array(live)
  end

  it "clears a byte channel after its last retained call is pruned" do
    call = relay_call("finished", state: "completed", completed_at: 2.days.ago, session_ref: "opaque-session")
    RuntimeRelay::ByteChannel.append(call.worker_key, call.session_ref, "finished output")

    described_class.perform_now(before: 1.day.ago)

    expect(RuntimeRelay::ByteChannel.read(call.worker_key, call.session_ref)[:chunks]).to be_empty
  end

  it "keeps a byte channel while another call still owns it" do
    old = relay_call("old", state: "completed", completed_at: 2.days.ago, session_ref: "shared")
    relay_call("live", state: "dispatched", session_ref: old.session_ref)
    RuntimeRelay::ByteChannel.append(old.worker_key, old.session_ref, "live output")

    described_class.perform_now(before: 1.day.ago)

    expect(RuntimeRelay::ByteChannel.read(old.worker_key, old.session_ref)[:chunks]).not_to be_empty
  end
end
