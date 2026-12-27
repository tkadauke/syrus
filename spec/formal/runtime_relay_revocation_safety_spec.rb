require "rails_helper"

# Conformance for RuntimeRelayRevocationSafety.lean. Hello and revocation use
# separate database connections, matching the hub and an operator process.
RSpec.describe "runtime relay revocation safety", :ci_only do
  self.use_transactional_tests = false

  let(:worker_key) { "relay-revocation-worker" }

  after do
    RuntimeRelayChunk.delete_all
    RuntimeRelayCall.delete_all
    RuntimeRelayDaemon.delete_all
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "matches claimed workers exactly as recorded in the fixture" do
    cases = JSON.parse(Rails.root.join("spec/fixtures/formal/runtime_relay_worker_match.json").read)
    cases.each do |test_case|
      expect(RuntimeRelay::Credential.matches_worker?(test_case.fetch("authorized"), test_case.fetch("claimed")))
        .to eq(test_case.fetch("matches")), test_case.inspect
    end
  end

  it "does not restore ownership from a daemon row read before revocation committed" do
    daemon = RuntimeRelayDaemon.create!(worker_key: worker_key)
    stale_daemon = RuntimeRelayDaemon.find_by!(worker_key: worker_key)
    daemon.update!(revoked_at: Time.current, connection_id: nil, disconnected_at: Time.current)
    frames = Queue.new
    link = RuntimeRelay::Hub::Link.new(authorized_key: worker_key, transmit: ->(json) { frames << JSON.parse(json) }, closer: ->(_reason) { })
    allow(RuntimeRelayDaemon).to receive(:find_or_initialize_by).and_return(stale_daemon)

    link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: worker_key))

    daemon.reload
    expect(daemon).to be_revoked
    expect(daemon).not_to be_connected

    link.receive(RuntimeRelay::Protocol.encode(:bytes, :chunk, session: "forged", data: "rejected\n"))
    expect(link).to be_closed
    expect(RuntimeRelayChunk.where(session_ref: "#{worker_key}/forged")).to be_empty
  end

  it "serializes hello and revocation across database connections" do
    RuntimeRelayDaemon.create!(worker_key: worker_key)
    link = RuntimeRelay::Hub::Link.new(authorized_key: worker_key, transmit: ->(_json) { }, closer: ->(_reason) { })

    run_concurrent_writers([
      ->(barrier) { barrier.wait(:race); link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: worker_key)) },
      lambda do |barrier|
        barrier.wait(:race)
        RuntimeRelayDaemon.revoke_worker!(worker_key)
      end
    ])

    expect(RuntimeRelayDaemon.find_by!(worker_key: worker_key)).to be_revoked
    link.receive(RuntimeRelay::Protocol.encode(:ctl, :ping))
    expect(link).to be_closed
  end

  it "serializes first hello and revocation before a daemon row exists" do
    link = RuntimeRelay::Hub::Link.new(authorized_key: worker_key, transmit: ->(_json) { }, closer: ->(_reason) { })

    run_concurrent_writers([
      ->(barrier) { barrier.wait(:race); link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: worker_key)) },
      ->(barrier) { barrier.wait(:race); RuntimeRelayDaemon.revoke_worker!(worker_key) }
    ])

    daemon = RuntimeRelayDaemon.find_by!(worker_key: worker_key)
    expect(daemon).to be_revoked
    expect(daemon).not_to be_connected
    link.receive(RuntimeRelay::Protocol.encode(:ctl, :ping))
    expect(link).to be_closed
  end
end
