RSpec.shared_context "browser MCP transport" do
  let(:client) { instance_spy(MCP::Client, call_tool: { "result" => { "content" => [] } }) }
  let(:transport) { instance_spy(MCP::Client::Stdio) }

  before do
    allow(MCP::Client).to receive(:new).and_call_original
    allow(MCP::Client).to receive(:new).with(transport: transport).and_return(client)
    SyrusBrowser::SessionRegistry.session_factory = ->(key) { SyrusBrowser::Session.new(key, transport: transport) }
  end

  after { SyrusBrowser::SessionRegistry.reset! }
end

RSpec.shared_context "browser input control" do
  include_context "browser MCP transport"

  let(:control_channel) { "runtime_session_#{runtime_session.id}_control" }
  let!(:prior_events) { ActionCable.server.pubsub.broadcasts(control_channel).size }

  def inputs_for(lease)
    ActionCable.server.pubsub.broadcasts(control_channel).drop(prior_events).filter_map do |payload|
      event = JSON.parse(payload)
      event.fetch("details") if event["type"] == "input" && event["lease_id"] == lease.id
    end
  end

  def deliver_during_abort(&delivery)
    started = Queue.new
    release = Queue.new
    completed = Queue.new
    allow(client).to receive(:call_tool) do
      started << :delivery
      release.pop
      completed << :delivery
      { "result" => { "content" => [] } }
    end

    mutation = Thread.new(&delivery)
    Timeout.timeout(60, Timeout::Error, "browser input never reached Playwright") { started.pop }
    # Transactional specs share a connection. Wait until abort actually
    # contends for it, since starting a thread can also block on file I/O.
    takeover = nil
    lock = RuntimeControlLease.connection.lock
    attempting = false
    allow(lock).to receive(:synchronize).and_wrap_original do |synchronize, &operation|
      if Thread.current == takeover && !attempting
        attempting = true
        started << :takeover
        synchronize.call do
          completed << :admission
          operation.call
        end
      else
        synchronize.call(&operation)
      end
    end
    ready = Queue.new
    takeover = Thread.new do
      ready.pop
      RuntimeControlLease.abort_agent_control!(runtime_session: runtime_session, reason: "operator takeover")
      completed << :takeover
    end

    ready << true
    Timeout.timeout(60, Timeout::Error, "operator takeover never blocked or completed") do
      started.pop
      Thread.pass while takeover.status == "run"
    end
    release.close
    Timeout.timeout(60, Timeout::Error, "browser delivery or takeover never completed") do
      takeover.value
      result = mutation.value
      expect(completed.pop(true)).to eq(:delivery)
      expect(completed.pop(true)).to eq(:admission)
      expect(completed.pop(true)).to eq(:takeover)
      result
    end
  ensure
    release.close
    [ mutation, takeover ].compact.each { |thread| thread.kill unless thread.join(60) }
  end
end
