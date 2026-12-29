require "rails_helper"

RSpec.describe DataInvariants::ChatToolSet do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:chat) { ChatSession.create!(user: user) }
  let(:target) { DataInvariants::Target.create!(name: "Local", adapter: "syrus") }
  let(:rule) { target.rules.create!(name: "Owners") }
  let(:other) { target.rules.create!(name: "Hidden") }
  let(:version) do
    # Historical inventory row with private SQL and cursor settings.
    record = rule.versions.build(number: 1, sql: "SELECT private_sql",
      evaluation: { cursor: { strategy: "append_only", columns: [ "private_column" ] } })
    record.save!(validate: false)
    record
  end
  let(:check) do
    rule.checks.create!(target: target, rule_version: version, scheduled_at: Time.current, trigger_kind: "manual",
      state: "failed", failure: { code: "execution_failed", message: "private_error" },
      observations: { cursor: { operation: "resume" } }, cursor_upper: [ "private_cursor" ])
  end
  let(:episode) do
    rule.violations.create!(target: target, fingerprint: "private_digest", identity_values: "private_identity",
      identity_generation: 1, first_detected_at: Time.current, last_detected_at: Time.current,
      detection_count: 2, current_evidence: { note: "private_row" })
  end

  before do
    %w[credential_store data_invariants].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
  end

  def grant(resource, owner = rule)
    owner.view_grants.create!(user_id: user.id, resource: resource)
  end

  def authorization(name, args)
    descriptor = DataInvariants::PermissionProvider.capability_descriptor("data_invariants/#{name}@v1")
    { tool_name: name, invocation_fingerprint: Permissions::InvocationFingerprint.call(descriptor: descriptor, arguments: args) }
  end

  def call_tool(name, **args)
    described_class.new.handle(name, args, chat_session: chat, permission_authorization: authorization(name, args))
  end

  def read(name, **args)
    result = call_tool(name, **args)
    expect(result.error?).to be_falsey
    text = result.content.first[:text]
    expect(text).not_to include("private_")
    JSON.parse(text)
  end

  def approved_read(name, **args)
    tool = Mcp::Sidecar.chat_tools(chat, tier: :deferred).find { |candidate| candidate.tool_name == name }
    response = tool.call(server_context: { chat_session: chat }, **args)
    pending = JSON.parse(response.content.first.fetch(:text))
    expect(pending.fetch("authorization_status")).to eq("waiting")
    request = ChatPendingAction.find(pending.fetch("pending_action_id"))
    item = request.authorization_items.sole
    Permissions::AuthorizationDecision.new(request:, item:, user:).call(decision: "approved")
    request.reload.execute_confirmation!(raise_on_error: true)
    expect(request.reload).to be_confirmed
    JSON.parse(request.payload.fetch("tool_result"))
  end

  it "rechecks partial revocation on an identical sidecar request after approval" do
    grant("rules")
    revoked = grant("rules", other)
    name = "list_data_invariant_rules"
    expect(approved_read(name).fetch("rules").pluck("id")).to contain_exactly(rule.id, other.id)
    revoked.destroy!
    expect(approved_read(name).fetch("rules").pluck("id")).to eq([ rule.id ])
  end

  it "delivers complete masked JSON and a resumable cursor for wide approved pages" do
    grant("violations")
    evidence = 32.times.to_h { |i| [ "column_#{i}".ljust(64, "x"), "private_row" ] }
    ids = 50.times.map do |i|
      episode.dup.tap { |copy| copy.update!(fingerprint: "digest_#{i}", current_evidence: evidence) }.id
    end
    name = "list_data_invariant_violations"
    page = approved_read(name, limit: 50)
    rows = page.fetch("violations")
    expect(rows.size).to be_between(1, 49)
    expect(rows.first.fetch("evidence").values.uniq).to eq([ "[redacted]" ])
    expect(rows.pluck("id")).to eq(ids.reverse.first(rows.size))
    cursor = page.fetch("next_before_id")
    expect(cursor).to eq(rows.last.fetch("id"))
    following = read(name, limit: 50, before_id: cursor)
    expect(following.fetch("violations").first.fetch("id")).to eq(ids.reverse[rows.size])
  end

  it "registers seven confidential, invocation-only tools and discovers only granted resources" do
    definitions = Syrus::PluginRegistry.all_tool_definitions(described_class)
    expect(definitions.size).to eq(7)
    definitions.each do |definition|
      descriptor = definition.fetch(:capability_descriptor)
      expect(descriptor.effects).to eq([ :confidential_read ])
      expect(descriptor.tool_set_bundle).to eq("knowledge@v1")
      expect(Permissions::CapabilityDescriptorAdapter.for_coworker_parity(descriptor).reuse_completed_result).to be(false)
      expect(descriptor.maximum_autonomy).to eq(:invocation)
      expect(descriptor.defaults.values.uniq).to eq([ :ask ])
      expect(descriptor.requestable_roles & AgentRole::WORKFLOW_ROLES).to be_empty
    end
    expect(described_class.available_for?(chat, tier: :deferred)).to be(false)
    grant("rules")
    tools = Mcp::Sidecar.chat_tools(chat, tier: :deferred)
    names = tools.map(&:tool_name)
    expect(names.grep(/data_invariant/)).to contain_exactly("list_data_invariant_rules", "read_data_invariant_rule")
    tool = tools.find { |candidate| candidate.tool_name == "read_data_invariant_rule" }
    expect(tool.capability_descriptor.resource_scope_for(rule_id: rule.id)).to eq("rule_id" => rule.id)
    response = tool.call(server_context: { chat_session: chat }, rule_id: rule.id)
    expect(response.content.first[:text]).to include("waiting")
    expect(response.content.first[:text]).not_to include(rule.name)
    PluginRecord.find_by!(name: "data_invariants").update!(enabled: false)
    expect(described_class.available_for?(chat, tier: :deferred)).to be(false)
    expect(call_tool("list_data_invariant_rules").error?).to be(true)
  end

  it "checks the exact invocation, rule scope, resource and revocation even after discovery" do
    name = "read_data_invariant_rule"
    access = grant("rules")
    expect(user).not_to be_admin
    expect(described_class.new.handle(name, {}, run_id: 1).error?).to be(true)
    expect(described_class.new.handle(name, { rule_id: rule.id }, chat_session: chat).error?).to be(true)
    expect(described_class.new.handle(name, { rule_id: rule.id }, chat_session: chat,
      permission_authorization: authorization(name, rule_id: other.id)).error?).to be(true)
    expect(call_tool(name, rule_id: other.id).error?).to be(true)
    expect(call_tool(name, rule_id: [ rule.id ]).error?).to be(true)
    expect(call_tool("read_data_invariant_check", check_id: check.id).error?).to be(true)
    expect(call_tool("list_data_invariant_job_links").error?).to be(true)
    expect(read(name, rule_id: rule.id).fetch("versions").sole).to include("strategy" => "append_only")
    access.destroy!
    expect(call_tool(name, rule_id: rule.id).error?).to be(true)
  end

  it "paginates within grants and exposes only safe failure and cursor state" do
    grant("rules")
    grant("rules", other)
    first = read("list_data_invariant_rules", limit: 1)
    expect(first.fetch("rules").sole.fetch("id")).to eq(other.id)
    expect(read("list_data_invariant_rules", before_id: first.fetch("next_before_id")).fetch("rules").sole.fetch("id")).to eq(rule.id)
    grant("checks")
    data = read("read_data_invariant_check", check_id: check.id).fetch("check")
    expect(data).to include("failure_code" => "execution_failed", "rule_version_id" => version.id)
    expect(data.fetch("cursor")).to include("operation" => "resume", "upper_set" => true)
    expect(read("list_data_invariant_checks", rule_id: rule.id).fetch("checks")).to eq([ data ])
    check.update!(state: "disabled", failure: { code: "version_activated" })
    expect(read("read_data_invariant_check", check_id: check.id).dig("check", "failure_code")).to eq("version_activated")
  end

  it "masks current and historical evidence and paginates the occurrence timeline" do
    grant("violations")
    episode.occurrences.create!(check: check, detected_at: Time.current, fingerprint: episode.fingerprint,
      evidence: { note: "private_value" })
    another = rule.checks.create!(target: target, rule_version: version, scheduled_at: Time.current, trigger_kind: "manual")
    latest = episode.occurrences.create!(check: another, detected_at: Time.current, fingerprint: episode.fingerprint,
      evidence: { note: nil })
    first = read("read_data_invariant_violation", violation_id: episode.id, limit: 1)
    expect(first.fetch("occurrences").sole.fetch("id")).to eq(latest.id)
    data = read("read_data_invariant_violation", violation_id: episode.id, before_id: first.fetch("next_before_id"))
    expect(data.fetch("occurrences").sole).to include("check_id" => check.id, "evidence" => { "note" => "[redacted]" })
    expect(read("list_data_invariant_violations").fetch("violations").sole.fetch("evidence")).to eq("note" => "[redacted]")
  end

  it "intersects link grants with canonical Job visibility" do
    grant("job_links")
    job = Factories.job(repository: Factories.repository(user: user))
    episode.job_links.create!(job_id: job.id)
    episode.job_links.create!(job_id: Factories.job.id)
    expect(read("list_data_invariant_job_links", violation_id: episode.id).fetch("job_links").sole)
      .to include("job_ref" => job.slug, "job_id" => job.id)
  end

  it "does not lend a coworker the operator's grant" do
    grant("rules")
    actor = double(kind: "coworker", permission_rules: double(entries: []))
    context = { chat_session: chat, agent_actor: actor }
    expect(described_class.new.handle("list_data_invariant_rules", {}, context).error?).to be(true)
    allow(actor.permission_rules).to receive(:entries).and_return([ { capability: "data_invariants.view_rules", approval_policy: "confirm" } ])
    expect(described_class.new.handle("list_data_invariant_rules", {}, context).error?).to be_falsey
    expect(described_class.new.handle("list_data_invariant_checks", {}, context).error?).to be(true)
  end
end
