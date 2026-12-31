require "rails_helper"

# Regression: a risky SSH command from an ordinary operator chat came back as a
# flat refusal -- "command requires explicit risky-command allowance" -- and
# created no approval request, so there was nothing for the operator to say yes
# to. SSH exec already declared the right capability descriptor and the broker
# already honoured an approved invocation; what was missing is that the
# operator-approval gate resolved descriptors only through McpToolRegistry,
# where a plugin-provided tool never appears. Ask, do not refuse.
RSpec.describe "operator approval for a risky SSH command" do
  let_it_be(:user) { Factories.user }
  let_it_be(:chat_session) { ChatSession.create!(user:) }

  before do
    PluginRecord.find_by!(name: "credential_store").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
  end

  def ssh_tool
    Mcp::Sidecar.mcp_tools_for(CredentialStore::ChatToolSet, tier: :deferred, chat_session: chat_session)
      .find { |tool| tool.tool_name == "credential_store_ssh_exec" }
  end

  def call_ssh(command:)
    ssh_tool.call(
      server_context: { chat_session: chat_session },
      credential: "homeassistant", host: "ha.example.internal", user: "root", command: command
    )
  end

  def requests = chat_session.pending_actions.where(action: "authorized_tool_call")

  it "asks the operator to approve a risky command instead of refusing it" do
    response = nil

    expect {
      response = call_ssh(command: 'sqlite3 -readonly /config/home-assistant_v2.db "select 1"')
    }.to change { requests.count }.by(1)

    expect(response).not_to be_error
    expect(JSON.parse(response.content.first.fetch(:text))).to include(
      "authorization_status" => "waiting", "pending_action_id" => requests.sole.id
    )
  end

  it "binds the request to this exact invocation" do
    call_ssh(command: 'sqlite3 -readonly /config/home-assistant_v2.db "select 1"')
    request = requests.sole
    descriptor = CredentialStore::PermissionProvider.capability_descriptor("ssh.execute/risky@v1")

    expect(request.payload).to include("tool_name" => "credential_store_ssh_exec")
    # The fingerprint the broker will recompute from its own arguments has to
    # match the one the approval is issued against, or an approved command
    # would still be refused. connect_timeout is absent on one side and must
    # not count.
    expect(request.authorization_items.first.invocation_fingerprint).to eq(
      Permissions::InvocationFingerprint.call(
        descriptor: descriptor,
        arguments: { credential: "homeassistant", host: "ha.example.internal", user: "root",
                     command: 'sqlite3 -readonly /config/home-assistant_v2.db "select 1"' }
      )
    )
  end

  it "asks for a read-only command too, because the capability declares ask for both" do
    expect { call_ssh(command: "ha core info") }.to change { requests.count }.by(1)

    # Not a side effect of routing through the gate: both SSH operations are
    # registered with an ask default, so this is the declared policy being
    # honoured rather than invented. An operator who wants reads to run
    # unattended grants a rule for ssh.execute/read@v1; that is the knob, and
    # it is the same knob a coworker would use.
    %w[ssh.execute/read@v1 ssh.execute/risky@v1].each do |operation|
      expect(CredentialStore::PermissionProvider.capability_descriptor(operation).defaults.values.uniq).to eq([ :ask ])
    end
  end

  it "records which operation the command classified as, not just the capability" do
    call_ssh(command: "ha core info")
    read_item = requests.sole.authorization_items.first

    expect(read_item.operation).to eq("ssh.execute/read")

    call_ssh(command: "rm -rf /tmp/whatever")
    risky_item = requests.where.not(id: read_item.chat_pending_action_id).sole.authorization_items.first

    expect(risky_item.operation).to eq("ssh.execute/risky")
  end
end
