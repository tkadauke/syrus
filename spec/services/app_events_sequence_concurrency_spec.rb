require "rails_helper"

RSpec.describe "AppEvents.next_sequence concurrency" do
  self.use_transactional_tests = false

  after do
    User.where(email_address: "sequence-race@example.com").delete_all
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "never assigns the same sequence number to two events broadcast concurrently for the same user" do
    user = Factories.user(email_address: "sequence-race@example.com")

    sequences = broadcast_concurrently(user, count: 8)

    expect(sequences.uniq.length).to eq(sequences.length)
    expect(sequences.sort).to eq((1..8).to_a)
  end

  def broadcast_concurrently(user, count:)
    results = Queue.new
    allow(AppUserChannel).to receive(:broadcast_to) do |_target, event|
      results << event.fetch("sequence")
    end

    callers = Array.new(count) do |i|
      ->(_barrier) { AppEvents.broadcast(user: user, type: "job.updated", resource: "job", id: i) }
    end
    run_concurrent_writers(callers, timeout: 60)

    # Every writer has finished, so missing broadcasts must fail without blocking.
    Array.new(results.size) { results.pop(true) }
  end
end
