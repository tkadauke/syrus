require "rails_helper"

RSpec.describe PendingActionTransition, :ci_only do
  self.use_transactional_tests = false

  after do
    User.where(email_address: "pending-action-transition-race@example.com")
      .find_each { |user| complete_memory_offboarding!(user) }
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "serializes transition sequences for concurrent item decisions" do
    user = Factories.user(email_address: "pending-action-transition-race@example.com")
    request = ChatPendingAction.create!(
      request_kind: "authorization_request",
      user: user,
      origin: user,
      subject: user,
      deduplication_key: "transition-race"
    )
    item_ids = 2.times.map do |index|
      request.authorization_items.create!(
        kind: "operation",
        capability: "mysql.data",
        operation: "write",
        operation_version: 1,
        resource_type: "mysql_connection",
        invocation_fingerprint: "sha256:#{index}"
      ).id
    end

    writers = item_ids.map do |item_id|
      lambda do |barrier|
        item = PendingActionItem.find(item_id)
        barrier.wait(:both_items_loaded)
        item.decide!("approved", principal: user, duration: "invocation")
      end
    end
    run_concurrent_writers(writers, timeout: 60, barrier_timeout: 60)

    sequences = request.transitions.order(:sequence).pluck(:sequence)
    expect(sequences).to eq((1..sequences.size).to_a)
    expect(request.transitions.where(event_type: "state_changed").pluck(:pending_action_item_id)).to match_array(item_ids)
  end
end
