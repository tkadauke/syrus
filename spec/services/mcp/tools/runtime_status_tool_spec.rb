require "rails_helper"

RSpec.describe Mcp::Tools::RuntimeStatusTool do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }

  before do
    enable_coding_mode!
    register_stub_runtime_provider!
  end
  after { Syrus::PluginRegistry.reset! }

  def call(server_context: { chat_session: chat_session }, **arguments)
    described_class.call(server_context: server_context, **arguments)
  end

  def payload(response)
    JSON.parse(response.content.first[:text], symbolize_names: true)
  end

  it "reports the chat's primary active session by default" do
    RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Browser", state: "stopped")
    primary = RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "b", provider_key: "stub", display_name: "Browser", state: "running", primary: true)

    body = payload(call)

    expect(body[:id]).to eq(primary.id)
    expect(body[:state]).to eq("running")
  end

  it "reports an explicit session_id" do
    session = RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Browser", state: "running")

    body = payload(call(session_id: session.id))

    expect(body[:id]).to eq(session.id)
  end

  it "durably reports a running session as failed when its provider resource is gone" do
    session = RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Browser", state: "running")
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?).and_return(false)

    body = payload(call(session_id: session.id))

    expect(body).to include(id: session.id, state: "failed", last_error: a_string_including("provider resource is missing"))
    expect(session.reload.metadata.fetch("runtime_liveness")).to include("status" => "dead")
  end

  it "skips a stale primary when resolving the default active session" do
    stale = RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Stale", state: "running", primary: true)
    live = RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "b", provider_key: "stub", display_name: "Live", state: "running")
    allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?) { |_provider, id| id == live.id }

    body = payload(call)

    expect(body).to include(id: live.id, state: "running")
    expect(stale.reload.state).to eq("failed")
  end

  it "includes the active agent input lease" do
    session = RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Browser", state: "running")
    lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input", reason: "testing")

    body = payload(call(session_id: session.id))

    expect(body[:active_agent_input_lease]).to include(id: lease.id, owner: "agent", mode: "input", state: "active")
  end

  it "returns nil for the lease when none is active" do
    session = RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Browser", state: "running")

    expect(payload(call(session_id: session.id))[:active_agent_input_lease]).to be_nil
  end

  it "reconciles an expired operation without requiring a retry" do
    session = RuntimeSession.create!(
      repository: repository, chat_session: chat_session, workspace_ref: "a",
      provider_key: "stub", display_name: "Browser", state: "building",
      metadata: { "runtime_operation" => { "id" => "abandoned-op", "kind" => "build", "state" => "active", "deadline_at" => 3.minutes.ago.iso8601 } }
    )
    lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "build", reason: "reload")
    session.update!(metadata: session.metadata.deep_merge("runtime_operation" => { "lease_id" => lease.id }))

    body = payload(call(session_id: session.id))

    expect(body).to include(state: "failed", last_error: a_string_including("exceeded its durable deadline"))
    expect(body[:operation]).to include(state: "timed_out", outcome: "provider_deadline_exceeded")
    expect(lease.reload.state).to eq("released")
    expect(session.reload.runtime_operation_logs.last.fetch("message")).to include("reconciliation released the fence")
  end

  it "keeps a just-expired operation fenced while the provider probe is inconclusive" do
    session = RuntimeSession.create!(
      repository: repository, chat_session: chat_session, workspace_ref: "a",
      provider_key: "stub", display_name: "Browser", state: "building",
      metadata: { "runtime_operation" => { "id" => "just-expired", "kind" => "build", "state" => "active", "deadline_at" => 1.second.ago.iso8601 } }
    )
    allow(RuntimeSessions::LivenessReconciler).to receive(:probe).and_return(:inconclusive)

    body = payload(call(session_id: session.id))

    expect(body).to include(state: "building")
    expect(body[:operation]).to include(state: "active")
  end

  it "keeps an expired operation fenced while another worker refreshes its durable heartbeat" do
    session = RuntimeSession.create!(
      repository: repository, chat_session: chat_session, workspace_ref: "a",
      provider_key: "browser", display_name: "Browser", state: "building",
      metadata: {
        "runtime_operation" => {
          "id" => "live-on-another-worker", "kind" => "build", "state" => "active",
          "deadline_at" => 1.minute.ago.iso8601, "heartbeat_at" => Time.current.iso8601
        }
      }
    )

    body = payload(call(session_id: session.id))

    expect(body).to include(state: "building", last_error: nil)
    expect(body[:operation]).to include(id: "live-on-another-worker", state: "active")
    expect(session.reload.runtime_operation_logs).to be_empty
  end

  it "keeps a slow operation fenced when a different executor observes its stale heartbeat" do
    session = RuntimeSession.create!(
      repository: repository, chat_session: chat_session, workspace_ref: "a",
      provider_key: "browser", display_name: "Browser", state: "building",
      metadata: {
        "runtime_operation" => {
          "id" => "slow-provider", "kind" => "build", "state" => "active",
          "caller_timeout_at" => 1.minute.ago.iso8601,
          "deadline_at" => 3.minutes.from_now.iso8601,
          "heartbeat_at" => 1.minute.ago.iso8601,
          "executor_id" => "another-live-process"
        }
      }
    )

    body = payload(call(session_id: session.id))

    expect(body).to include(state: "building", last_error: nil)
    expect(body[:operation]).to include(id: "slow-provider", state: "active")
    expect(session.reload.runtime_operation_logs).to be_empty
  end

  it "returns an error when there is no active session" do
    response = call

    expect(response).to be_error
    expect(response.content.first[:text]).to include("call runtime_start first")
  end

  it "returns an error for an unknown session_id" do
    response = call(session_id: 999_999_999)

    expect(response).to be_error
    expect(response.content.first[:text]).to include("not found")
  end
end
