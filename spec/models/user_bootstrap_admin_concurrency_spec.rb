require "rails_helper"

RSpec.describe "first-signup admin concurrency" do
  self.use_transactional_tests = false

  let(:attrs) { { email_address: "user@example.com", password: "supersecret" } }

  before { clear_user_records! }

  after do
    clear_user_records!
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "promotes exactly one concurrent first signup" do
    users = create_users_concurrently([
      attrs,
      attrs.merge(email_address: "two@example.com")
    ])

    expect(users.count(&:admin?)).to eq(1)
    expect(User.admin.count).to eq(1)
  end

  def create_users_concurrently(attribute_sets)
    users = Queue.new
    writers = attribute_sets.map do |attributes|
      lambda do |barrier|
        barrier.wait(:before_signup)
        users << User.create!(attributes)
      end
    end
    run_concurrent_writers(writers, timeout: 60, barrier_timeout: 60)

    Array.new(attribute_sets.size) { users.pop(true) }
  end

  def clear_user_records!
    User.find_each { |user| complete_memory_offboarding!(user) }
    BootstrapLock.delete_all
  end
end
