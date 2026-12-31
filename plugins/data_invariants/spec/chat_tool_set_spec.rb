require "rails_helper"
require_relative "support/external_reader"

RSpec.describe DataInvariants::ChatToolSet do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:chat) { ChatSession.create!(user: user) }
  let_it_be(:target) { DataInvariants::Target.create!(name: "Local", adapter: "syrus") }
  let_it_be(:rule) { target.rules.create!(name: "Owners") }
  let_it_be(:other) { target.rules.create!(name: "Hidden") }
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

  def pending_request(name, **args)
    tool = Mcp::Sidecar.chat_tools(chat, tier: :deferred).find { |candidate| candidate.tool_name == name }
    response = tool.call(server_context: { chat_session: chat }, **args)
    pending = JSON.parse(response.content.first.fetch(:text))
    expect(pending.fetch("authorization_status")).to eq("waiting")
    ChatPendingAction.find(pending.fetch("pending_action_id"))
  end

  def approved_read(name, **args)
    request = pending_request(name, **args)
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

  it "registers confidential, invocation-only tools and discovers only granted resources" do
    definitions = Syrus::PluginRegistry.all_tool_definitions(described_class)
    views = DataInvariants::PermissionProvider::VIEW_OPERATIONS
    actions = DataInvariants::PermissionProvider::ACTION_OPERATIONS
    expect(definitions.pluck(:name)).to match_array(views.keys + actions.keys)
    definitions.select { |entry| views.key?(entry[:name]) }.each do |definition|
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
    expect(names & definitions.pluck(:name)).to match_array(views.select { |_, resource| resource == "rules" }.keys)
    tool = tools.find { |candidate| candidate.tool_name == "read_data_invariant_rule" }
    expect(tool.capability_descriptor.resource_scope_for(rule_id: rule.id)).to eq("rule_id" => rule.id)
    response = tool.call(server_context: { chat_session: chat }, rule_id: rule.id)
    expect(JSON.parse(response.content.first[:text]).fetch("authorization_status")).to eq("waiting")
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
    # Historical links predate instruction snapshots.
    episode.job_links.insert_all!([ { job_id: job.id } ])
    episode.job_links.insert_all!([ { job_id: Factories.job.id } ])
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

  describe "rule operations" do
    let(:user) { admin }
    include_context "authorized external invariant reader"
    let(:engine) { "mysql" }
    let(:draft) do
      { sql: "SELECT id FROM private_accounts", identity_columns: [ "id" ],
        cursor: { strategy: "append_only", columns: [ "id" ] }, settings: { max_rows: 10 } }
    end
    let(:create_args) { { target_id: target.id, name: "Customers", draft: draft, confirm: true } }
    let(:database) { target.database(context: McpToolContext.from_chat_session(chat)) }
    let(:created) { read("create_data_invariant_rule", **create_args) }
    let(:refs) do
      { target_id: target.id, rule_id: created.fetch("rule_id"), version_id: created.fetch("version_id") }
    end

    before do
      adapter = database
      allow(DataInvariants::Database).to receive(:for).and_call_original
      allow(DataInvariants::Database).to receive(:for).with(target, context: satisfy(&:chat?)).and_return(adapter)
      allow(adapter).to receive(:source_current?).with(source).and_return(true)
      @preview_count = 0
      allow(adapter).to receive(:preview) do |_, on_plan:, on_columns:, **|
        @preview_count += 1
        on_plan.call("type" => "ALL", "key" => nil, "Extra" => "private plan")
        2.times { |pass| on_columns.call([ "id" ], pass) }
        source
      end
      allow(adapter).to receive(:verify) do |_, on_columns:, **|
        2.times { |pass| on_columns.call([ "id" ], pass) }
        source
      end
    end

    it "binds approval to numeric profile IDs and redacts unsafe labels from discovery" do
      profile.update!(label: "mysql://reader:private_password@db.example.org")
      result = approved_read("list_data_invariant_connections", target_id: target.id)
      expect(result.fetch("connections").sole).to eq("id" => profile.id, "database" => "reports", "engine" => engine)
      args = { target_id: target.id, connection_id: profile.id, confirm_reset: true }
      item = pending_request("bind_data_invariant_connection", **args, confirm: true).authorization_items.sole
      expect(item.normalized_arguments).to eq(args.stringify_keys)
      expect(item.resource_scope).to eq(args.except(:confirm_reset).stringify_keys)
    end

    it "omits authorization headers, keys and bearer tokens from profile metadata" do
      profile.update!(label: "Authorization: Bearer abc123", default_database: "api_key=abc123")
      expect(read("list_data_invariant_connections", target_id: target.id).fetch("connections").sole)
        .to eq("id" => profile.id, "engine" => engine)
    end

    it "omits bare tokens from approved connection discovery" do
      profile.update!(label: "sk-" + "a" * 32, default_database: "github_pat_" + "b" * 36)
      result = approved_read("list_data_invariant_connections", target_id: target.id)
      expect(result.fetch("connections").sole).to eq("id" => profile.id, "engine" => engine)
    end

    it "preserves active rules and replica bindings when the two IDs coincide" do
      replica = profile.dup
      replica.update!(label: "Replica")
      target.update!(replica_connection_id: replica.id, replica_credential_id: credential.id)
      read("enable_data_invariant_rule", **refs, confirm: true, operation: "full_reset")
      result = call_tool("bind_data_invariant_connection", target_id: target.id, connection_id: profile.id,
        replica_connection_id: profile.id, confirm: true, confirm_reset: true)
      expect(result.error?).to be(true)
      expect(target.reload.attributes.values_at("connection_id", "replica_connection_id")).to eq([ profile.id, replica.id ])
      expect(target.rules.find(refs[:rule_id])).to have_attributes(enabled: true, active_version_id: refs[:version_id])
    end

    it "remaps an unavailable profile only with reset confirmation and requires fresh publication and activation" do
      args = refs.merge(confirm: true)
      read("enable_data_invariant_rule", **args, operation: "full_reset")
      owner = target.rules.find(args[:rule_id])
      replacement = profile.dup
      replacement.update!(label: "Reports copy")
      profile.update!(agentic_access_enabled: false)
      list = read("list_data_invariant_connections", target_id: target.id)
      expect(list.fetch("connections")).to eq([ { "id" => replacement.id, "engine" => engine,
        "database" => "reports", "label" => "Reports copy" } ])
      expect(list["reset_required"]).to be(true)
      bind = "bind_data_invariant_connection"
      selection = { target_id: target.id, connection_id: replacement.id, confirm: true }
      expect(call_tool(bind, **selection).error?).to be(true)
      expect(owner.reload).to be_enabled
      expect(read(bind, **selection, confirm_reset: true)).to include("republish_required" => true)
      expect(owner.reload).not_to be_enabled
      expect(owner.active_version_id).to be_nil
      expect(owner).to be_connection_changed
      reject_saved_test = lambda do
        expect do
          expect(call_tool("test_data_invariant_rule", **refs).error?).to be(true)
        end.not_to change { @preview_count }
      end
      reject_saved_test.call
      expect(read("enable_data_invariant_rule", **args, operation: "full_reset")).to include("status" => "invalid_activation")
      target.reload
      updated = read("update_data_invariant_rule", **args.except(:version_id), expected_number: 1, draft: draft)
      expect(updated.dig("test", "status")).to eq("ok")
      expect(owner.reload).not_to be_enabled
      expect(owner.current_version.evaluation).to include("identity_generation" => 2, "connection_id" => replacement.id)
      expect(owner).not_to be_connection_changed
      reject_saved_test.call
      expect(read("enable_data_invariant_rule", **args.merge(version_id: updated.fetch("version_id")),
        operation: "full_reset")).to include("state" => "enabled")
    end

    it "distinguishes cursor operations in approval evidence without changing the resource scope" do
      args = refs.merge(confirm: true)
      read("enable_data_invariant_rule", **args, operation: "full_reset")
      %w[resume full_reset rewind].each do |operation|
        extra = operation == "rewind" ? { from_check_id: 42 } : {}
        request = pending_request("enable_data_invariant_rule", **args, operation: operation, **extra)
        item = request.authorization_items.sole
        expect(item.resource_scope).to eq(refs.merge(extra).stringify_keys)
        expect(item.normalized_arguments).to eq(item.resource_scope.merge("operation" => operation))
        presented = Permissions::RequestPresenter.new(request, current_user: user).as_json
        expect(presented[:items].sole[:arguments]).to eq(item.normalized_arguments)
      end
    end

    it "records boolean identity decisions without exposing SQL, bind values or arbitrary text" do
      query = draft.merge(sql: "SELECT id FROM private_accounts WHERE name = ?",
        parameters: [ { name: "name", type: "text", value: "private_value" } ])
      ids = refs.except(:version_id).merge(expected_number: 1)
      [ true, false ].each do |decision|
        request = pending_request("update_data_invariant_rule", **ids, draft: query, confirm: true,
          confirm_same_identity: decision)
        item = request.authorization_items.sole
        expect(item.resource_scope).to eq(ids.stringify_keys)
        expect(item.normalized_arguments).to eq(ids.stringify_keys.merge("confirm_same_identity" => decision))
      end
      descriptor = DataInvariants::PermissionProvider.capability_descriptor("data_invariants/enable_data_invariant_rule@v1")
      expect(descriptor.redact(operation: "private_text", confirm_same_identity: "true")).to eq({})
    end

    it "requires an exact audited approval and stages immutable versions, preserving the active version" do
      result = approved_read("create_data_invariant_rule", **create_args)
      expect(result).to include("state" => "draft", "number" => 1)
      expect(result.to_json).not_to include("private")
      item = ChatPendingAction.last.authorization_items.sole
      expect(item.normalized_arguments).to eq("target_id" => target.id)
      expect(item.capability).to eq("data_invariants.edit_rules")
      owner = target.rules.find(result.fetch("rule_id"))
      expect(owner.current_version.evaluation).to include("author_id" => user.id, "max_rows" => 10)
      args = { target_id: target.id, rule_id: owner.id, confirm: true }
      activation = read("enable_data_invariant_rule", **args, version_id: owner.current_version.id, operation: "full_reset")
      expect(activation.dig("test", "explain", "full_scans")).to eq(1)
      edit = args.merge(expected_number: 1, draft: draft.merge(settings: { max_rows: 12 }))
      expect(read("update_data_invariant_rule", **edit)).to include("number" => 2, "state" => "enabled")
      expect(read("update_data_invariant_rule", **edit)).to include("status" => "stale_version")
      expect(owner.reload.active_version.number).to eq(1)
      expect(owner.current_version.number).to eq(2)
    end

    it "stages a reset, queues the exact version with chat scope and stops it on disable" do
      args = refs.merge(confirm: true)
      read("enable_data_invariant_rule", **args, operation: "full_reset")
      owner = target.rules.find(refs[:rule_id])
      read("reset_data_invariant_cursor", **args, operation: "full_reset")
      expect(owner.reload.pending_cursor).to eq("operation" => "full_reset")
      expect(owner.checks).to be_empty
      expect(call_tool("run_data_invariant_rule", **args.merge(version_id: refs[:version_id] + 1)).error?).to be(true)
      expect(read("run_data_invariant_rule", **args)).to include("state" => "queued")
      record = owner.checks.sole
      expect(record.runtime_usage).to include("chat_session_id" => chat.id)
      expect(record.observations.dig("cursor", "operation")).to eq("full_reset")
      credential.update!(allowed_surfaces: [ "admin" ])
      expect(read("disable_data_invariant_rule", **args)).to include("state" => "disabled")
      expect(record.reload.state).to eq("disabled")
    end

    it "returns the bounded report and exact warnings without writing evaluation state" do
      args = refs
      owner = target.rules.find(args[:rule_id])
      original = owner.attributes
      counts = -> { [ DataInvariants::Rule, DataInvariants::RuleVersion, DataInvariants::Check, DataInvariants::Violation, Job ].map(&:count) }
      expect do
        report = read("test_data_invariant_rule", **args)
        expect(report).to include("status" => "ok", "classification" => "read_only_select")
        expect(report.fetch("warnings")).to include("order_by_unique_key", "review_full_scan_filters", "check_indexes_on_filter_and_order_columns")
        expect(read("test_data_invariant_rule", target_id: target.id, draft: draft.merge(cursor: {})))
          .to include("status" => "invalid_definition", "cursor" => "invalid")
        bad = create_args.merge(name: "Unsafe", draft: draft.merge(sql: "DELETE FROM accounts"))
        expect(read("create_data_invariant_rule", **bad).dig("test", "classification")).to eq("rejected")
      end.not_to change(&counts)
      expect(owner.reload.attributes).to eq(original)
    end

    it "rejects unconfirmed, substituted, ambiguous and out-of-scope calls before a query" do
      name = "create_data_invariant_rule"
      expect(database).not_to receive(:preview)
      expect(described_class.new.handle(name, create_args, chat_session: chat).error?).to be(true)
      expect(described_class.new.handle(name, create_args, chat_session: chat,
        permission_authorization: authorization(name, create_args.merge(name: "Different"))).error?).to be(true)
      [ { confirm: "true" }, { target_id: [ target.id ] }, { target: target.name }, { rule_id: rule.id },
        { draft: draft.merge(credential_id: credential.id) } ].each do |change|
        expect(call_tool(name, **create_args.merge(change)).error?).to be(true)
      end
      expect(call_tool("test_data_invariant_rule", target_id: target.id, draft: draft, version_id: 1).error?).to be(true)
      credential.update!(allowed_surfaces: [ "admin" ])
      expect(call_tool(name, **create_args).error?).to be(true)
      credential.update!(allowed_surfaces: [], scope_type: "user", scope_id: Factories.user.id)
      expect(call_tool(name, **create_args).error?).to be(true)
    end

    context "as a non-administrator" do
      let(:user) { Factories.user(admin: false) }

      it "allows a scoped non-admin to select by ID and rechecks the exact grant on use" do
        grant = target.action_grants.create!(user_id: user.id, action: "connections")
        name = "list_data_invariant_connections"
        expect(read(name, target_id: target.id).fetch("connections").sole["id"]).to eq(profile.id)
        args = { target_id: target.id, connection_id: profile.id, confirm: true }
        bind = "bind_data_invariant_connection"
        expect(read(bind, **args)).to include("connection_id" => profile.id)
        expect(call_tool(bind, **args, credential_id: credential.id).error?).to be(true)
        expect(call_tool(bind, **args.merge(connection_id: profile.label)).error?).to be(true)
        credential.update!(allowed_surfaces: [ "admin" ])
        expect(read(name, target_id: target.id)["connections"]).to be_empty
        expect(call_tool(bind, **args).error?).to be(true)
        grant.destroy!
        expect(call_tool(name, target_id: target.id).error?).to be(true)
      end

      it "batches action grants during discovery and reflects revocations on the next pass" do
        discover = lambda do |*actions|
          reads = []
          capture = lambda do |*, payload|
            reads << payload[:sql] if payload[:sql].match?(/SELECT .*data_invariants_action_grants/i)
          end
          allowed = DataInvariants::PermissionProvider::ACTION_OPERATIONS.select { |_, (action, _)| actions.include?(action) }
          ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
            names = described_class.tool_definitions(tier: :deferred, chat_session: chat).pluck(:name)
            expect(names).to match_array(allowed.keys)
          end
          # Discovery normally needs one bulk read. Allow a second authorization
          # lookup, but never a separate grant lookup for every candidate tool.
          expect(reads.size).to be <= 2
          reads.size
        end
        target.action_grants.create!(user_id: user.id, action: "test")
        baseline = discover.call(:test)
        grant = target.action_grants.create!(user_id: user.id, action: "edit")
        expect(discover.call(:test, :edit)).to be <= baseline
        grant.destroy!
        discover.call(:test)
      end

      it "limits test, edit, activation, cursor and execution grants to their target and rechecks queued authority" do
        target.action_grants.create!(user_id: user.id, action: "test")
        expect(described_class.available_for?(chat, tier: :deferred)).to be(true)
        expect(read("test_data_invariant_rule", target_id: target.id, draft: draft)).to include("status" => "ok")
        other_target = target.dup
        other_target.update!(name: "Other")
        expect(call_tool("test_data_invariant_rule", target_id: other_target.id, draft: draft).error?).to be(true)
        expect(call_tool("create_data_invariant_rule", **create_args).error?).to be(true)
        target.action_grants.create!(user_id: user.id, action: "edit")
        args = refs.merge(confirm: true)
        expect(call_tool("enable_data_invariant_rule", **args, operation: "full_reset").error?).to be(true)
        target.action_grants.create!(user_id: user.id, action: "activate")
        expect(call_tool("enable_data_invariant_rule", **args, operation: "full_reset").error?).to be(true)
        target.action_grants.create!(user_id: user.id, action: "cursor")
        expect(read("enable_data_invariant_rule", **args, operation: "full_reset")).to include("status" => "invalid_activation")
        access = target.action_grants.create!(user_id: user.id, action: "run")
        expect(read("enable_data_invariant_rule", **args, operation: "full_reset")).to include("state" => "enabled")
        record = DataInvariants::Check.find(read("run_data_invariant_rule", **args).fetch("check_id"))
        access.destroy!
        expect(call_tool("run_data_invariant_rule", **args).error?).to be(true)
        expect(database).not_to receive(:scan)
        DataInvariants::CheckJob.perform_now(record.id)
        expect(record.reload.state).to eq("unavailable")
      end

      it "denies every action even with a matching invocation fingerprint" do
        DataInvariants::ViewGrant::RESOURCES.each { |resource| grant(resource) }
        expect(database).not_to receive(:preview)
        DataInvariants::RuleTools::INPUTS.each do |name, (_, required, _)|
          args = create_args.merge(rule_id: rule.id, version_id: 1, expected_number: 1, operation: "full_reset").slice(*required)
          args[:draft] = draft if name == "test_data_invariant_rule"
          expect(call_tool(name, **args).error?).to be(true), name
        end
        expect(rule.checks).to be_empty
        expect(rule.versions).to be_empty
      end
    end
  end
end
