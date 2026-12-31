require "rails_helper"

# Conformance for MultiItemAuthorization: an operator and the permanent-rule
# reconciler contend through the real request/item locks, while the background
# effect boundary records how many times the request was dispatched.
RSpec.describe "MultiItemAuthorization model conformance", :ci_only do
  self.use_transactional_tests = false

  let(:email) { "multi-item-authorization-#{SecureRandom.hex(6)}@example.com" }
  let(:user) { Factories.user(email_address: email) }
  let(:repository) { Factories.repository(user:) }
  let(:chat_session) { ChatSession.create!(user:, repository:, title: "Multi-item authorization") }
  let(:role) { AgentRole::CHAT_PLANNER }
  let(:schema) { Permissions::ResourceScopeSchema.new(type: :none) }
  let(:descriptor) do
    Permissions::CapabilityDescriptor.new(
      capability: "communication.chat@v1", operation: "communication.chat/send@v1",
      effects: %i[external_write], risk: :medium, requestable_roles: [ role ],
      defaults: { role => :ask }, maximum_autonomy: :permanent,
      authority_durations: %i[invocation permanent], breadth_ceilings: { tool: :permanent },
      resource_scope: schema, constraint_fields: {},
      classifier: ->(_arguments) { { operation: "communication.chat/send@v1", confidence: :certain } },
      fingerprint_normalizer: ->(arguments) { arguments }, redactor: ->(arguments) { arguments }
    )
  end

  before do
    allow(Permissions::Catalog).to receive(:descriptors).and_return([ descriptor ])
    allow_any_instance_of(Permissions::AuthorizationDecision).to receive(:permission_descriptor).and_return(descriptor)
  end

  after do
    chat_session.destroy! if chat_session.persisted?
    # Non-transactional: the operator's permanent rule outlives its owner.
    PermissionRule.where(owner_user_id: User.where(email_address: email).select(:id)).delete_all
    PermissionRuleAuditEvent.delete_all if defined?(PermissionRuleAuditEvent)
    complete_memory_offboarding!(User.find_by(email_address: email)) if User.exists?(email_address: email)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def request(key, item_count: 1)
    ChatPendingAction.create!(
      request_kind: "authorization_request", user:, repository:, chat_session:, origin: chat_session,
      subject: user, runtime_role: role, purpose: key, action: "authorized_tool_call",
      deduplication_key: key, payload: { "tool_name" => "communication_chat_send", "arguments" => {} }
    ).tap do |record|
      item_count.times do |index|
        record.authorization_items.create!(
          kind: "operation", capability: "communication.chat", capability_version: 1,
          operation: "communication.chat/send", operation_version: 1, resource_type: "none", resource_scope: {},
          normalized_arguments: {}, invocation_fingerprint: "fingerprint-#{key}-#{index}", effects: [ "external_write" ],
          policy_chain: [], decisive_rule: {}, requested_durations: %w[invocation permanent]
        )
      end
    end
  end

  it "dispatches once after operator and reconciler approvals cover every item" do
    source = request("source")
    candidate = request("candidate", item_count: 2)
    first, second = candidate.authorization_items.order(:id).to_a
    source.update!(state: "confirmed")
    draft = Permissions::RuleDraft.from_request_item(
      user:, request: candidate, item: first, duration: "permanent", breadth: "tool"
    )

    Permissions::AuthorizationDecision.new(request: candidate, item: first, user:).call(
      decision: "approved", smart: { duration: "permanent", breadth: "tool", digest: draft.preview.digest }
    )
    rule = first.reload.resulting_authority
    expect(candidate.reload).to be_pending

    results = Queue.new
    callers = [
      lambda do |barrier|
        barrier.wait(:final_approval)
        results << Permissions::AuthorizationDecision.new(
          request: ChatPendingAction.find(candidate.id), item: PendingActionItem.find(second.id), user:
        ).call(decision: "approved").execution_enqueued
      end,
      lambda do |barrier|
        barrier.wait(:final_approval)
        results << Permissions::PermanentAuthorityReconciler.call(
          rule: PermissionRule.find(rule.id), source_request: ChatPendingAction.find(source.id)
        ).include?(candidate)
      end
    ]

    expect {
      run_concurrent_writers(callers, timeout: 60, barrier_timeout: 60)
    }.to have_enqueued_job(ChatPendingActionConfirmationJob).with(candidate.id).once

    expect(2.times.map { results.pop }).to contain_exactly(true, false)
    expect(candidate.reload).to be_confirming
    expect(candidate.authorization_items.reload).to all(be_approved)
    expect(AuthorizedInvocation.where(pending_action_item: candidate.authorization_items).pluck(:pending_action_item_id))
      .to match_array(candidate.authorization_items.ids)
  end
end
