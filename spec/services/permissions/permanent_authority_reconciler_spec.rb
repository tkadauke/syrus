require "rails_helper"

RSpec.describe Permissions::PermanentAuthorityReconciler, :ci_only do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user:) }
  let_it_be(:chat_session) { ChatSession.create!(user:, repository:, title: "Permissions") }
  let(:role) { AgentRole::CHAT_PLANNER }
  let(:schema) { Permissions::ResourceScopeSchema.new(type: :none) }
  let(:send_descriptor) { descriptor("communication.chat/send@v1") }
  let(:delete_descriptor) { descriptor("communication.chat/delete@v1") }

  before do
    allow(Permissions::Catalog).to receive(:descriptors).and_return([ send_descriptor, delete_descriptor ])
  end

  def descriptor(operation)
    Permissions::CapabilityDescriptor.new(
      capability: "communication.chat@v1", operation:, effects: %i[external_write], risk: :medium,
      requestable_roles: [ role ], defaults: { role => :ask }, maximum_autonomy: :permanent,
      authority_durations: %i[invocation chat_session job permanent],
      breadth_ceilings: %i[family tool resource].index_with(:permanent), resource_scope: schema,
      constraint_fields: { "channel" => :string },
      classifier: ->(_arguments) { { operation:, confidence: :certain } },
      fingerprint_normalizer: ->(arguments) { arguments }, redactor: ->(arguments) { arguments }
    )
  end

  def request(key, operation: "communication.chat/send", arguments: {}, owner: user, subject: user, repo: repository, request_role: role)
    session = owner == user && repo == repository ? chat_session : ChatSession.create!(user: owner, repository: repo, title: key)
    ChatPendingAction.create!(
      request_kind: "authorization_request", user: owner, repository: repo, chat_session: session,
      origin: session, subject:, runtime_role: request_role, purpose: key, action: "authorized_tool_call",
      deduplication_key: key, payload: { "tool_name" => operation.tr("./", "_"), "arguments" => arguments }
    ).tap do |record|
      record.authorization_items.create!(
        kind: "operation", capability: "communication.chat", capability_version: 1,
        operation:, operation_version: 1, resource_type: "none", resource_scope: {},
        normalized_arguments: arguments, invocation_fingerprint: "fingerprint-#{key}", effects: [ "external_write" ],
        policy_chain: [], decisive_rule: {}, requested_durations: %w[invocation chat_session job permanent]
      )
    end
  end

  def permanent_rule(source, breadth: "tool")
    item = source.authorization_items.sole
    draft = Permissions::RuleDraft.from_request_item(user:, request: source, item:, duration: "permanent", breadth:)
    draft.apply!(digest: draft.preview.digest, actor: user)
  end

  %w[chat_session job].each do |duration|
    it "resolves only the matching #{duration} lifetime, without spending unrelated leases" do
      allow(Mcp::ActorToolResolver).to receive(:resolve).and_return(Struct.new(:descriptor).new(send_descriptor))
      source, sibling, outside = request("source"), request("inside"), request("outside")
      if duration == "job"
        job = Factories.job_record(user:, repository:)
        [ source, sibling ].each { |record| record.update!(origin: job, chat_session: nil) }
        outside.update!(origin: Factories.job_record(user:, repository:), chat_session: nil)
      else
        session = ChatSession.create!(user:, repository:, title: "Other")
        outside.update!(origin: session, chat_session: session)
      end
      item = source.authorization_items.sole
      draft = Permissions::RuleDraft.from_request_item(user:, request: source, item:, duration:, breadth: "tool")
      expect(draft.preview).to be_valid
      expect(draft.additional_matches(source)).to eq(1)
      result = Permissions::AuthorizationDecision.new(request: source, item:, user:).call(
        decision: "approved", smart: { duration:, breadth: "tool", digest: draft.preview.digest })
      expect(result.additional_resolved).to eq(1)
      expect(sibling.reload).to be_confirming
      expect(sibling.authorization_items.sole).to have_attributes(selected_duration: duration, resulting_authority: item.reload.resulting_authority)
      expect(outside.reload).to be_pending
    end
  end

  def reserve_last_use(source, candidate)
    tool = ->(**) { Mcp::Tools.success(result: "delivered") }
    allow(Mcp::ActorToolResolver).to receive(:resolve).and_return(Struct.new(:descriptor, :tool).new(send_descriptor, tool))
    candidate.authorization_items.sole.update!(invocation_fingerprint: Permissions::InvocationFingerprint.call(descriptor: send_descriptor, arguments: {}))
    draft = Permissions::RuleDraft.from_request_item(user:, request: source, item: source.authorization_items.sole, duration: "chat_session")
    lease = draft.apply!(digest: draft.preview.digest, actor: user)
    lease.update!(max_uses: 1)

    expect(described_class.call(rule: lease, source_request: source)).to contain_exactly(candidate)
    lease
  end

  it "executes a reserved last use exactly once and leaves later calls pending" do
    source, candidate, later = request("source"), request("candidate"), request("later")
    lease = reserve_last_use(source, candidate)
    expect(candidate.reload.execute_confirmation!(raise_on_error: true)).to be_truthy
    expect(candidate.reload).to be_confirmed
    expect(candidate.authorization_items.sole.authorized_invocation).to be_succeeded
    expect(candidate.execute_confirmation!).to be_falsey
    expect(lease.reload.used_count).to eq(1)
    expect(later.reload).to be_pending
  end

  it "rejects a reservation that expires before claim even with another matching lease" do
    source, candidate = request("source"), request("candidate")
    lease = reserve_last_use(source, candidate)
    other = lease.dup
    other.update!(used_count: 0)
    lease.update!(expires_at: 1.minute.ago)

    expect(candidate.reload.execute_confirmation!).to be_falsey
    expect(candidate.authorization_items.sole.authorized_invocation).to be_invalidated
    expect(other.reload.used_count).to eq(0)
  end

  it "loads standing rules and open parent Jobs in batches for a preview" do
    source = request("source")
    draft = Permissions::RuleDraft.from_request_item(user:, request: source, item: source.authorization_items.sole, duration: "permanent")
    expect(draft.preview).to be_valid
    reads = lambda do |expected|
      queries = []
      listener = lambda do |*, payload|
        queries << payload[:sql] if payload[:sql].match?(/FROM\s+["`]?(?:permission_rules|jobs)\b/i)
      end
      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
        expect(draft.additional_matches(source)).to eq(expected)
      end
      queries.size
    end
    request("first").update!(origin: Factories.run(user:, repository:))
    baseline = reads.call(1)
    3.times { |i| request("more-#{i}").update!(origin: Factories.run(user:, repository:, issue_number: i + 100)) }
    expect(reads.call(4)).to be <= baseline
  end

  it "does not lock or load associations individually for unrelated pending operations" do
    source = request("source")
    rule = permanent_rule(source)
    reads = lambda do
      queries = []
      listener = lambda do |*, payload|
        queries << payload[:sql] if payload[:sql].match?(/FROM\s+["`]?(?:permission_rules|jobs|runs|users|pending_action_items|chat_pending_actions)\b/i)
      end
      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
        expect(described_class.call(rule:, source_request: source)).to be_empty
      end
      queries.size
    end
    request("first", operation: "communication.chat/delete").update!(origin: Factories.run(user:, repository:))
    baseline = reads.call
    4.times do |i|
      request("more-#{i}", operation: "communication.chat/delete").update!(origin: Factories.run(user:, repository:, issue_number: i + 100))
    end
    expect(reads.call).to be <= baseline
  end

  it "leaves a partly covered request and its lease untouched until every operation is covered" do
    source = request("source")
    candidate = request("candidate")
    sibling = request("other", operation: "communication.chat/delete")
    second = sibling.authorization_items.sole.dup
    second.chat_pending_action = candidate
    second.save!
    item = source.authorization_items.sole
    draft = Permissions::RuleDraft.from_request_item(user:, request: source, item:, duration: "chat_session", breadth: "tool")
    lease = draft.apply!(digest: draft.preview.digest, actor: user)

    expect(described_class.call(rule: lease, source_request: source)).to be_empty
    expect(candidate.authorization_items.reload).to all(be_pending)
    expect(lease.reload.used_count).to eq(0)
    expect(AuthorizedInvocation.where(authority: lease)).to be_empty
  end

  it "skips expired leases and denied operations even when their subjects match" do
    source = request("source")
    candidate = request("candidate")
    item = source.authorization_items.sole
    draft = Permissions::RuleDraft.from_request_item(user:, request: source, item:, duration: "chat_session", breadth: "tool")
    lease = draft.apply!(digest: draft.preview.digest, actor: user)
    lease.update!(expires_at: 1.minute.ago)
    expect(described_class.call(rule: lease, source_request: source)).to be_empty
    rule = permanent_rule(source)
    deny = Permissions::RuleDraft.from_request_item(user:, request: source, item:, duration: "permanent", policy: "deny")
    deny.apply!(digest: deny.preview.digest, actor: user)
    expect(described_class.call(rule:, source_request: source)).to be_empty
    expect(candidate.reload).to be_pending
    expect(candidate.authorization_items.sole.authorized_invocation).to be_nil
  end

  it "counts a covered grant-only request without issuing or replaying an invocation" do
    source = request("source")
    candidate = request("grant")
    candidate.update!(action: Permissions::PermissionRequest::ACTION, payload: { requested_duration: "permanent" })
    rule = permanent_rule(source)
    expect(described_class.call(rule:, source_request: source)).to contain_exactly(candidate)
    expect(candidate.reload).to be_confirmed
    expect(candidate.authorization_items.sole.authorized_invocation).to be_nil
    expect(described_class.call(rule:, source_request: source)).to be_empty
  end

  it "reconciles every covered exact operation through the existing execution queue without duplicating rules" do
    source = request("source")
    first = request("first")
    second = request("second")
    rule = permanent_rule(source)

    expect {
      expect(described_class.call(rule:, source_request: source)).to contain_exactly(first, second)
    }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(first.id).once
      .and have_enqueued_job(ChatPendingActionConfirmationJob).with(second.id).once
    expect([ first.reload.state, second.reload.state ]).to eq(%w[confirming confirming])
    expect(first.authorization_items.sole).to have_attributes(
      state: "approved", selected_duration: "permanent", resulting_authority: rule
    )
    expect(AuthorizedInvocation.where(authority: rule).count).to eq(2)
    expect(PermissionRule.for_owner(user).count).to eq(1)

    expect(described_class.call(rule:, source_request: source)).to be_empty
    expect(AuthorizedInvocation.where(authority: rule).count).to eq(2)
  end

  it "approves the remaining items after the operator approved part of a multi-item request" do
    source = request("source")
    candidate = request("candidate")
    operator_item = candidate.authorization_items.sole
    reconciler_item = candidate.authorization_items.create!(
      kind: "operation", capability: "communication.chat", capability_version: 1,
      operation: "communication.chat/send", operation_version: 1, resource_type: "none", resource_scope: {},
      normalized_arguments: {}, invocation_fingerprint: "fingerprint-candidate-second", effects: [ "external_write" ],
      policy_chain: [], decisive_rule: {}, requested_durations: %w[invocation chat_session job permanent]
    )
    allow(Mcp::ActorToolResolver).to receive(:resolve).and_call_original
    allow(Mcp::ActorToolResolver).to receive(:resolve).with(hash_including(tool_name: "communication_chat_send"))
      .and_return(Mcp::ActorToolResolver::Resolution.new(descriptor: send_descriptor))
    source.update!(state: "confirmed")
    draft = Permissions::RuleDraft.from_request_item(
      user:, request: candidate, item: operator_item, duration: "permanent", breadth: "tool"
    )

    Permissions::AuthorizationDecision.new(request: candidate, item: operator_item, user:).call(
      decision: "approved", smart: { duration: "permanent", breadth: "tool", digest: draft.preview.digest }
    )
    rule = operator_item.reload.resulting_authority
    expect {
      expect(described_class.call(rule:, source_request: source)).to contain_exactly(candidate)
    }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(candidate.id).once

    expect([ operator_item.reload.state, reconciler_item.reload.state ]).to eq(%w[approved approved])
    expect(candidate.reload).to be_confirming
    expect(AuthorizedInvocation.where(pending_action_item: candidate.authorization_items).count).to eq(2)
  end

  it "uses policy breadth and keeps different operations pending until a family grant covers them" do
    source = request("source")
    same_operation = request("same")
    different_operation = request("different", operation: "communication.chat/delete")

    tool_rule = permanent_rule(source, breadth: "tool")
    expect(described_class.call(rule: tool_rule, source_request: source)).to contain_exactly(same_operation)
    expect(different_operation.reload).to be_pending

    family_source = request("family-source")
    family_rule = permanent_rule(family_source, breadth: "family")
    expect(described_class.call(rule: family_rule, source_request: family_source)).to contain_exactly(different_operation)
  end

  it "leaves requests outside a resource constraint pending" do
    source = request("source", arguments: { "channel" => "releases" })
    covered = request("covered", arguments: { "channel" => "releases" })
    different = request("different", arguments: { "channel" => "incidents" })

    rule = permanent_rule(source, breadth: "resource")

    expect(described_class.call(rule:, source_request: source)).to contain_exactly(covered)
    expect(different.reload).to be_pending
  end

  it "isolates candidates by owner, subject, role, and repository and skips terminal races" do
    source = request("source")
    other_user = Factories.user
    other_repository = Factories.repository(user:)
    different_owner = request("other-owner", owner: other_user, subject: other_user, repo: Factories.repository(user: other_user))
    different_subject = request("other-subject", subject: Factories.user)
    different_role = request("other-role", request_role: AgentRole::CHAT_CODING)
    different_repository = request("other-repository", repo: other_repository)
    cancelled = request("cancelled").tap { |record| record.update!(state: "cancelled") }

    expect(described_class.call(rule: permanent_rule(source), source_request: source)).to be_empty
    expect([ different_owner, different_subject, different_role, different_repository, cancelled ].map { |record| record.reload.state })
      .to eq(%w[pending pending pending pending cancelled])
  end

  it "is invoked by a permanent decision and emits the existing pending-action update" do
    source = request("source")
    sibling = request("sibling")
    draft = Permissions::RuleDraft.from_request_item(
      user:, request: source, item: source.authorization_items.sole, duration: "permanent", breadth: "tool"
    )
    allow(Mcp::ActorToolResolver).to receive(:resolve).and_call_original
    allow(Mcp::ActorToolResolver).to receive(:resolve).with(hash_including(tool_name: "communication_chat_send"))
      .and_return(Mcp::ActorToolResolver::Resolution.new(descriptor: send_descriptor))
    allow(AppEvents).to receive(:broadcast)

    Permissions::AuthorizationDecision.new(
      request: source, item: source.authorization_items.sole, user:
    ).call(decision: "approved", smart: { duration: "permanent", breadth: "tool", digest: draft.preview.digest })

    expect(sibling.reload).to be_confirming
    expect(PermissionRule.for_owner(user).count).to eq(1)
    expect(AuthorizedInvocation.where(authority: source.authorization_items.sole.resulting_authority).pluck(:pending_action_item_id))
      .to contain_exactly(source.authorization_items.sole.id, sibling.authorization_items.sole.id)
    expect(AppEvents).to have_received(:broadcast).with(
      hash_including(user:, resource: "chat", id: chat_session.id,
        changed: [ "pending_action_updated" ], payload: hash_including(pending_action_id: sibling.id, state: "confirming"))
    )
  end
end
