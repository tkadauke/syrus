require "rails_helper"

# A coworker whose MySQL access was approved could list and describe tables
# but every query was refused with "permission policy denies this operation":
# the query descriptors were not requestable by coworker roles, so a coworker
# was never even asked, while an ordinary chat gets an approval card.
RSpec.describe "MySQL queries by a coworker" do
  let_it_be(:owner) { Factories.user(admin: true) }
  let_it_be(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Monica", handle: "monica-mysql-read",
      workspace_repo: "https://github.com/example/workspace.git")
  end
  let_it_be(:connection) { Factories.mysql_connection(agentic_access_enabled: true) }
  let(:execute_descriptor) { Permissions::Catalog.find!(capability: "mysql.query@v1", operation: "mysql.query/execute@v1") }
  let(:read_descriptor) { Permissions::Catalog.find!(capability: "mysql.query@v1", operation: "mysql.query/read@v1") }
  let(:context) do
    { role: AgentRole::COWORKER_CHAT, agent_id: coworker.id, agent_actor: coworker,
      subject_selector_type: "agent", subject_selector_id: coworker.id.to_s }
  end

  before do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    # The rule an approval of the coworker's mysql.read request writes.
    agent_rule!(capability: "mysql.read@v1", operation: "mysql.connection/list@v1", breadth: "family")
  end

  def agent_rule!(capability:, operation:, resource_scope: {}, breadth: "resource")
    draft = Permissions::RuleDraft.new(user: owner, attributes: {
      capability:, operation:, resource_scope:, breadth:, role: AgentRole::COWORKER_CHAT, policy: "allow", duration: "permanent",
      subject_selector_type: "agent", subject_selector_id: coworker.id.to_s, subject_type: coworker.class.name
    })
    preview = draft.preview
    expect(preview).to be_valid, preview.errors.inspect
    draft.apply!(digest: preview.digest, actor: owner)
  end

  def authorize(sql)
    Permissions::Management.new(owner).authorize(
      descriptor: execute_descriptor, role: AgentRole::COWORKER_CHAT,
      resource_scope: { "mysql_connection_id" => connection.id },
      arguments: { sql:, mysql_connection_id: connection.id }, context:
    ).decision
  end

  it "asks about a coworker's first read query instead of refusing it" do
    expect(authorize("SELECT COUNT(*) FROM jobs").policy).to eq(:ask)
  end

  it "runs a coworker's read queries once read queries are granted, as for any chat" do
    agent_rule!(capability: "mysql.query@v1", operation: "mysql.query/read@v1",
      resource_scope: { "kind" => "query", "mysql_connection_id" => connection.id })

    expect(authorize("SELECT COUNT(*) FROM jobs").policy).to eq(:allow)
    expect(authorize("UPDATE jobs SET state = 'closed'").policy).to eq(:ask)
  end

  it "lets coworkers request query access like any chat" do
    [ read_descriptor, execute_descriptor ].each do |descriptor|
      expect(descriptor.requestable_roles).to include(AgentRole::COWORKER_CHAT, AgentRole::COWORKER)
      expect(descriptor.defaults.fetch(AgentRole::COWORKER_CHAT)).to eq(:ask)
    end
  end
end
