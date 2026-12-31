require "rails_helper"

RSpec.describe Mcp::Tools::RuntimeInputTool, full_chat_access: :all do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }
  let_it_be(:session) do
    RuntimeSession.create!(repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Stub", state: "running", primary: true)
  end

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

  it "goes through the provider's lease enforcement and is rejected without a lease" do
    session
    body = payload(call(event: { type: "click" }))

    expect(body).to eq(error: "lease_required")
  end

  it "is delivered once the agent holds an active input lease" do
    session
    RuntimeControlLease.acquire!(
      runtime_session: session, owner: "agent", owner_ref: "coding_mode_chat:#{chat_session.id}",
      mode: "input", reason: "click a button"
    )

    body = payload(call(event: { type: "click" }))

    expect(body).to eq(delivered: { type: "click" })
  end

  it "overwrites caller-supplied control identity metadata" do
    RuntimeControlLease.acquire!(
      runtime_session: session, owner: "agent", owner_ref: "coding_mode_chat:#{chat_session.id}",
      mode: "input", reason: "click a button"
    )

    body = payload(call(event: {
      type: "click", "_runtime_control_owner" => "user", "_runtime_control_owner_ref" => "operator:other"
    }))

    expect(body).to eq(delivered: { type: "click" })
  end

  it "quarantines a result after the authorizing input lease is replaced" do
    original = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input", reason: "click a button")
    allow_any_instance_of(stub_runtime_provider_class).to receive(:input) do
      original.release!
      RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input", reason: "takeover")
      { delivered: "provider payload must not escape" }
    end

    response = call(event: { type: "click" })

    expect(response).to be_error
    expect(response.content.first[:text]).to include("control_lease_changed")
    expect(response.content.first[:text]).not_to include("provider payload")
    expect(session.reload.runtime_operation_logs.last.fetch("message")).to include("control_lease_changed")
  end

  context "from a visual review Run that started the session" do
    let_it_be(:job) { Factories.job(repository: repository, user: user) }
    let(:run) { job.initial_run.tap { |value| value.step.update_column(:kind, "visual_review") } }
    let(:run_session) do
      RuntimeSession.create!(repository: repository, job: job, workflow: run.workflow, run: run, workspace_ref: "b",
        provider_key: "stub", display_name: "Stub", state: "running", primary: true)
    end
    let(:run_context) { { run_id: run.id } }

    before { allow(Mcp::Tools).to receive(:run_from_context).with(run_context).and_return(run) }

    it "is delivered without the reviewer acquiring a lease first" do
      run_session

      expect(payload(call(server_context: run_context, event: { type: "click" }))).to eq(delivered: { type: "click" })
      expect(run_session.reload.active_agent_input_lease).to have_attributes(owner_ref: "visual_review_run:#{run.id}")
    end

    it "is still rejected while an operator controls the session" do
      RuntimeControlLease.acquire!(runtime_session: run_session, owner: "user", owner_ref: "operator:#{user.id}", mode: "input")

      expect(payload(call(server_context: run_context, event: { type: "click" }))).to eq(error: "lease_required")
    end
  end

  it "rejects a non-object event" do
    session
    response = call(event: "click")

    expect(response).to be_error
    expect(response.content.first[:text]).to include("event must be an object")
  end
end
