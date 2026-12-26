require "rails_helper"

RSpec.describe "RelaySessionBinding model conformance" do
  cases = FormalConformance.cases("relay_session_binding")

  it "covers every ownership combination and both representative namespaces" do
    facts = cases.map { |row| row.values_at("numeric_ref", "runtime_exists", "runtime_owned", "worker_call_exists") }.uniq
    expect(facts).to match_array([ false, true ].product(*([ [ false, true ] ] * 3)))
    expect(cases.map { |row| row.fetch("worker") }.uniq).to contain_exactly("worker-a", "worker.b")
    expect(cases).to all(satisfy { |row| row.fetch("session") == (row.fetch("numeric_ref") ? "17" : "opaque-session") })
  end

  cases.each_with_index do |example, index|
    it "matches ownership and namespace case #{index}" do
      worker = example.fetch("worker")
      session_ref = example.fetch("session")
      link = RuntimeRelay::Hub::Link.new(authorized_key: worker, transmit: ->(_frame) { })
      link.instance_variable_set(:@worker_key, worker)

      runtime_scope = class_double(RuntimeSession).as_stubbed_const
      runtime_relation = double("runtime session relation")
      allow(runtime_scope).to receive(:select).with(:id, :metadata).and_return(runtime_relation)
      record = if example.fetch("runtime_exists")
        instance_double(RuntimeSession, relay_worker_key: example.fetch("runtime_owned") ? worker : "other-worker")
      end
      allow(runtime_relation).to receive(:find_by).with(id: session_ref).and_return(record)

      call_scope = double("relay call relation")
      allow(RuntimeRelayCall).to receive(:where).with(worker_key: worker, session_ref: session_ref).and_return(call_scope)
      allow(call_scope).to receive(:exists?).and_return(example.fetch("worker_call_exists"))

      actual = link.send(:session_owned?, session_ref)
      expect(actual).to eq(example.fetch("media_accepted"))
      expect(actual).to eq(example.fetch("bytes_accepted"))
      expect(RuntimeRelay::MediaBus.stream_name(worker, session_ref)).to eq(example.fetch("media_name"))
      expect(RuntimeRelay::ByteChannel.scoped(worker, session_ref)).to eq(example.fetch("byte_scope"))
    end
  end
end
