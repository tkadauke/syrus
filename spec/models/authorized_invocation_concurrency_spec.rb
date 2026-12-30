require "rails_helper"

RSpec.describe AuthorizedInvocation, :ci_only do
  include ConcurrentWriterHelper
  self.use_transactional_tests = false

  after do
    # The claim/revocation example uses a randomized address; leaving its
    # authorization request behind skews counts in unrelated specs.
    users = User.where(email_address: %w[
      authorization-decision-race@example.com
      authorized-invocation-race@example.com
    ]).or(User.where("email_address LIKE ?", "authorized-invocation-claim-revocation-race-%@example.com"))
    # Approving an item issues a lease, and a lease is not destroyed with its
    # owner, so it has to be cleaned before the user row goes -- afterwards
    # there is nothing left to find it by. These examples run without a
    # surrounding transaction, so anything missed here is committed, and
    # unrelated specs assert an empty lease table.
    PermissionLease.where(owner_user_id: users.select(:id)).delete_all
    users.find_each { |user| complete_memory_offboarding!(user) }
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "allows only one concurrent approver dispatch to claim a token" do
    user = Factories.user(email_address: "authorized-invocation-race@example.com")
    request = ChatPendingAction.create!(request_kind: "authorization_request", user:, origin: user,
      subject: user, deduplication_key: "authorized-invocation-race")
    item = request.authorization_items.create!(kind: "operation", capability: "mysql.data", operation: "write",
      operation_version: 1, resource_type: "mysql_connection", invocation_fingerprint: "sha256:race")
    item.decide!("approved", principal: user, duration: "invocation")
    invocation = described_class.issue!(pending_action_item: item, tool_name: "mysql_write")

    results = Queue.new
    callers = 2.times.map do |index|
      ->(barrier) do
        claim = described_class.find(invocation.id)
        barrier.wait(:both_loaded)
        results << claim.claim!(fingerprint: "sha256:race", claimant: user,
          claim_key: "approver-#{index}", revalidate: ->(_) { true }, origin_resumable: ->(_) { true }).status
      end
    end
    run_concurrent_writers(callers, timeout: 60, barrier_timeout: 60)

    expect(2.times.map { results.pop }).to contain_exactly(:claimed, :unavailable)
    expect(invocation.reload).to be_claimed
  end

  it "allows only one concurrent decision on an authorization item" do
    suffix = SecureRandom.hex(6)
    user = Factories.user(email_address: "authorization-decision-race@example.com")
    request = ChatPendingAction.create!(request_kind: "authorization_request", user:, origin: user,
      subject: user, deduplication_key: "authorization-decision-race-#{suffix}")
    item = request.authorization_items.create!(kind: "operation", capability: "mysql.data", operation: "write",
      operation_version: 1, resource_type: "mysql_connection", invocation_fingerprint: "sha256:decision-race")

    results = Queue.new
    callers = %w[approved denied].map do |decision|
      ->(barrier) do
        candidate = PendingActionItem.find(item.id)
        barrier.wait(:both_loaded)
        results << [ decision, candidate.decide!(decision, principal: user, duration: decision == "approved" ? "invocation" : nil) ]
      end
    end
    run_concurrent_writers(callers, timeout: 60, barrier_timeout: 60)

    outcomes = 2.times.map { results.pop }
    expect(outcomes.map(&:last)).to contain_exactly(true, false)
    winner = outcomes.find(&:last).first
    expect(item.reload.state).to eq(winner)
    expect(item.transitions.where(event_type: "state_changed").count).to eq(1)
  end

  it "serializes issuance with authority revocation" do
    user = Factories.user(email_address: "authorized-invocation-race@example.com")
    request = ChatPendingAction.create!(request_kind: "authorization_request", user:, origin: user,
      subject: user, deduplication_key: "authorized-invocation-revocation-race")
    item = request.authorization_items.create!(kind: "operation", capability: "mysql.data", operation: "write",
      operation_version: 1, resource_type: "mysql_connection", invocation_fingerprint: "sha256:revoke-race")
    item.decide!("approved", principal: user, duration: "invocation")
    lease = PermissionLease.create!(
      owner_user: user, subject_selector_type: "workflow_role", subject_selector_id: "implementer",
      capability: "mysql.data", operation: "write", resource_type: "mysql_connection",
      resource_scope: {}, constraints: {}, effects: [], duration_kind: "invocation",
      invocation_fingerprint: "sha256:revoke-race", max_uses: 1, issued_by_user: user
    )

    issued = Queue.new
    creating = Queue.new
    revoking = Queue.new
    allow(described_class).to receive(:create!).and_wrap_original do |create, attributes|
      creating << true
      revoking.pop
      create.call(attributes)
    end

    issuer = ->(_) { issued << described_class.issue!(pending_action_item: item, authority: lease, tool_name: "mysql_write") }
    revoker = lambda do |_|
      creating.pop
      authority = PermissionLease.find(lease.id)
      revoking << true
      authority.revoke!(actor: user)
    end
    run_concurrent_writers([ issuer, revoker ], timeout: 60)

    expect(issued.pop.reload).to be_invalidated
  end

  it "serializes claim revalidation with authority revocation" do
    suffix = SecureRandom.hex(6)
    user = Factories.user(email_address: "authorized-invocation-claim-revocation-race-#{suffix}@example.com")
    request = ChatPendingAction.create!(request_kind: "authorization_request", user:, origin: user,
      subject: user, deduplication_key: "authorized-invocation-claim-revocation-race-#{suffix}")
    item = request.authorization_items.create!(kind: "operation", capability: "mysql.data", operation: "write",
      operation_version: 1, resource_type: "mysql_connection", invocation_fingerprint: "sha256:claim-revoke-race")
    item.decide!("approved", principal: user, duration: "invocation")
    lease = PermissionLease.create!(
      owner_user: user, subject_selector_type: "workflow_role", subject_selector_id: "implementer",
      capability: "mysql.data", operation: "write", resource_type: "mysql_connection",
      resource_scope: {}, constraints: {}, effects: [], duration_kind: "invocation",
      invocation_fingerprint: "sha256:claim-revoke-race", max_uses: 1, issued_by_user: user
    )
    invocation = described_class.issue!(pending_action_item: item, authority: lease, tool_name: "mysql_write")

    revalidating = Queue.new
    revoking = Queue.new
    claim_result = Queue.new
    claimant = lambda do |_|
      claim_result << invocation.claim!(fingerprint: "sha256:claim-revoke-race", claimant: user,
        claim_key: "claim-revoke-race-#{suffix}", origin_resumable: ->(_) { true },
        revalidate: ->(_) do
          revalidating << true
          revoking.pop
          !PermissionLease.find(lease.id).revoked_at?
        end)
    end
    revoker = lambda do |_|
      revalidating.pop
      authority = PermissionLease.find(lease.id)
      revoking << true
      authority.revoke!(actor: user)
    end
    run_concurrent_writers([ claimant, revoker ], timeout: 60)

    expect(claim_result.pop).to be_claimed
    expect(invocation.reload).to be_claimed
    expect(lease.reload).to be_revoked_at
  end
end
