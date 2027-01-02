require "rails_helper"

RSpec.describe "Permission and routing actions", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:job) { Factories.job_record(user:, repository:) }

  before { sign_in_as(user) }

  def read(command = nil, **options)
    body = { account: user.id, provider: "core.access", route: "/permissions/inbox", selection: [], command:, query: "" }
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: body.merge(options), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows")
  end

  def pending_request(durations)
    row = ChatPendingAction.create!(request_kind: "authorization_request", user:, repository:, origin: job,
      subject: user, runtime_role: "implementer", purpose: "Publish a status update", deduplication_key: SecureRandom.uuid)
    row.authorization_items.create!(kind: "operation", capability: "communication.chat@v1", capability_version: 1,
      operation: "send@v1", operation_version: 1, resource_type: "job", resource_scope: {}, normalized_arguments: {},
      invocation_fingerprint: "draft", effects: [], policy_chain: [], decisive_rule: {}, requested_durations: durations)
    row
  end

  it "restricts one-time approvals and rejects the entire selection after a decision" do
    once = pending_request(%w[invocation])
    other = pending_request(%w[job])
    expect(read("approveOnce", query: "publish").pluck("id")).to eq([ once.id.to_s ])
    selection = read("deny").map { |choice| choice.except("label") }
    expect(selection.pluck("id")).to match_array([ once.id, other.id ].map(&:to_s))
    expect(read(selection:).pluck("key")).to include("review")
    post "/api/v1/app/permission_requests/#{once.id}/decide", params: { decision: "approved", duration: "invocation", action_account: user.id, action_revision: once.updated_at.iso8601(6) }, as: :json
    expect(once.reload.state).to eq("confirmed")
    expect(read(selection:).pluck("key")).not_to include("review")
    expect(read("dismiss").pluck("id")).to eq([ other.id.to_s ])
  end

  it "only exposes available providers and the actor's own account references" do
    other = Factories.user
    [ user, other ].each do |owner|
      owner.provider_accounts.create!(provider_key: "claude", authentication_kind: "claude_oauth_token",
        credential_payload: { "claude_oauth_token" => "private-value" }, position: 0)
    end

    account = user.provider_accounts.first
    %w[editAccount testAccount removeAccount].each do |key|
      rows = read(key)
      expect(rows.pluck("id")).to eq([ account.public_id ])
      expect(rows.to_json).not_to include("private-value")
    end
    expect(read("editAccount", query: "##{other.provider_accounts.first.public_id}")).to be_empty
  end

  it "binds routing to the requested manager scope without falling back to personal rules" do
    focus = { type: "provider_routing", id: "user/#{user.id}", revision: "1" }
    expect(read(focus:).pluck("key")).to include("explain", "addRouting", "reorder")
    expect(read(focus: focus.merge(id: "user/#{Factories.user.id}")).pluck("key")).not_to include("addRouting")
    expect(read(focus: focus.merge(id: "job/#{job.id}")).pluck("key")).to include("addRouting")
    expect(read(focus: focus.merge(id: "repository/0")).pluck("key")).not_to include("addRouting")
  end

  it "rejects changed requests even when the decision arrives after a successful lookup" do
    row = pending_request(%w[invocation])
    choice = read("dismiss").first
    row.update!(purpose: "Different operation")
    delete "/api/v1/app/permission_requests/#{row.id}", params: { action_revision: choice.fetch("revision"), action_account: user.id }
    expect(response).to have_http_status(:conflict)
    expect(row.reload).to be_pending
    delete "/api/v1/app/permission_requests/#{row.id}", params: { action_revision: row.updated_at.iso8601(6), action_account: user.id }
    expect(row.reload).to be_dismissed
  end

  it "rejects stale routing deletions and only removes the reviewed rule" do
    focus = { type: "provider_routing", id: "user/#{user.id}", revision: "1" }
    rule = ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "default", candidates: [ { "provider" => "codex" } ])
    choice = read("deleteRouting", focus:).first
    rule.update!(enabled: !rule.enabled?)
    path = "/api/v1/app/credentials/provider_routing_rules/#{rule.id}"
    delete path, params: { action_account: user.id, action_revision: choice.fetch("revision") }
    expect(response).to have_http_status(:conflict)
    expect(rule.reload).to be_persisted
    delete path, params: { action_account: user.id, action_revision: read("deleteRouting", focus:).first.fetch("revision") }
    expect(response).to have_http_status(:no_content)
    expect(ProviderRoutingRule.exists?(rule.id)).to be(false)
  end

  it "withdraws delegation creation when a provider goes offline but keeps owner revocation" do
    providers = [ Struct.new(:provider_key).new("reviewer") ]
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:approval_provider).and_return(providers)
    delegation = user.approval_provider_delegations.create!(provider_key: "reviewer", capability: Permissions::Catalog.descriptors.first.capability,
      resource_type: "job", resource_scope: { job_id: [ job.id ] })
    expect(read.pluck("key")).to include("delegate")
    providers.clear
    expect(read.pluck("key")).not_to include("delegate")
    expect(read("revokeDelegation").pluck("id")).to eq([ delegation.id.to_s ])
    delegation.revoke!(actor: user)
    expect(read("revokeDelegation")).to be_empty
  end

  it "keeps a replacement committed after the initial account read during removal" do
    account = user.provider_accounts.create!(provider_key: "claude", authentication_kind: "claude_oauth_token",
      credential_payload: { "claude_oauth_token" => "original" }, position: 0)
    choice = read("removeAccount").first
    replaced = false
    # Interleave the replacement after the database has returned the old
    # snapshot and before the controller consumes that result.
    replace = lambda do |*args|
      event = args.last
      next if replaced || event[:name] != "ProviderAccount Load" || !event[:sql].include?("public_id")

      replaced = true
      account.update!(credential_payload: { "claude_oauth_token" => "replacement" })
    end
    ActiveSupport::Notifications.subscribed(replace, "sql.active_record") do
      delete "/api/v1/app/provider_accounts/#{account.public_id}", params: { action_revision: choice.fetch("revision"), action_account: user.id }
    end
    expect(response).to have_http_status(:conflict)
    expect(account.reload.credential_payload.fetch("claude_oauth_token")).to eq("replacement")
  end

  it "batches smart request lookup as the number of eligible choices grows" do
    descriptor = Permissions::CapabilityDescriptor.new(
      capability: "communication.chat@v1", operation: "send@v1", effects: %i[external_write], risk: :medium,
      requestable_roles: [ AgentRole::CHAT_PLANNER ], defaults: { AgentRole::CHAT_PLANNER => :ask },
      maximum_autonomy: :permanent, authority_durations: %i[invocation permanent],
      resource_scope: Permissions::ResourceScopeSchema.new(type: :none),
      classifier: ->(_arguments) { { operation: "send@v1", confidence: :certain } },
      fingerprint_normalizer: ->(arguments) { arguments }, redactor: ->(arguments) { arguments }
    )
    allow(Permissions::Catalog).to receive(:descriptors).and_return([ descriptor ])
    session = ChatSession.create!(user:, repository:, title: "Reports")
    add_request = lambda do
      row = pending_request(%w[invocation permanent])
      row.update!(action: "authorized_tool_call", origin: session, chat_session: session, runtime_role: AgentRole::CHAT_PLANNER)
      row.authorization_items.sole.update!(resource_type: "none")
      row.id.to_s
    end
    ids = [ add_request.call ]
    lookup_cost = lambda do
      count = 0
      counter = ->(*args) { count += 1 if args.last[:sql].start_with?("SELECT") && !args.last[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        expect(read("draft").pluck("id")).to match_array(ids)
      end
      count
    end
    expect(read("similar").pluck("id")).to match_array(ids)
    get "/api/v1/app/permission_requests/#{ids.first}", as: :json
    expect(response.parsed_body.dig("request", "items", 0, "smart_options")).to be_present
    baseline = lookup_cost.call
    5.times { ids << add_request.call }
    # Allow one extra batch for association loading, independent of row count.
    expect(lookup_cost.call).to be <= baseline + 1

    grant_only = ChatPendingAction.find(add_request.call)
    grant_only.update!(action: Permissions::PermissionRequest::ACTION, payload: { "requested_duration" => "permanent" })
    expect(read("draft", query: "##{grant_only.id}")).to be_empty
    expect(read("similar", query: "##{grant_only.id}").pluck("id")).to eq([ grant_only.id.to_s ])
  end

  it "refuses a provider test or removal after the account changes" do
    account = user.provider_accounts.create!(provider_key: "claude", authentication_kind: "claude_oauth_token",
      credential_payload: { "claude_oauth_token" => "private-value" }, position: 0)
    choice = read("testAccount").first
    guard = { action_revision: choice.fetch("revision"), action_account: user.id }
    account.update!(label: "Different label")
    path = "/api/v1/app/provider_accounts/#{account.public_id}"
    post "#{path}/test", params: guard, as: :json
    expect(response).to have_http_status(:conflict)
    delete path, params: guard
    expect(response).to have_http_status(:conflict)
    expect(account.reload).to be_persisted
  end

  it "consumes exactly the reviewed selection, rejecting an outdated member atomically" do
    rows = Array.new(2) { pending_request(%w[invocation]) }
    targets = read("deny").map { |row| row.except("label") }
    body = { action_account: user.id, action_targets: targets, request_ids: targets.pluck("id").map(&:to_i), decision: "denied" }
    rows.last.update!(purpose: "Changed")
    post "/api/v1/app/permission_requests/batch_decide", params: body, as: :json
    expect(response).to have_http_status(:conflict)
    expect(rows.map(&:reload)).to all(be_pending)
    body[:action_targets] = read("deny").map { |row| row.except("label") }
    post "/api/v1/app/permission_requests/batch_decide", params: body, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(rows.map(&:reload)).to all(be_rejected)
  end

  it "offers only active actor-owned policy rules for editing or revocation" do
    mine, foreign = [ user, Factories.user ].map do |owner|
      PermissionRule.create!(owner_user: owner, created_by_user: owner, updated_by_user: owner,
        subject_selector_type: "interactive_chat", capability: "test.read@v1", operation: "read@v1",
        resource_type: "none", resource_scope: {}, constraints: {}, policy: "allow",
        policy_layer: "agent", source: "operator", provenance: {}, subject_role_keys: [])
    end
    expect(read("editRule", query: "test.read").pluck("id")).to eq([ mine.id.to_s ])
    expect(read("revokeRule", query: "##{foreign.id}")).to be_empty
    mine.revoke!(actor: user)
    expect(read("revokeRule", query: "##{mine.id}")).to be_empty
  end
end
