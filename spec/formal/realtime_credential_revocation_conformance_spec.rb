require "rails_helper"

RSpec.describe "Realtime credential revocation model conformance", :ci_only do
  self.use_transactional_tests = false

  # Non-transactional: every User an example creates is committed, and a later
  # spec that counts Users (bootstrap admission) would see it.
  after do
    User.where(id: @user_ids).find_each { |user| complete_memory_offboarding!(user) } if @user_ids
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def create_user(**attributes)
    Factories.user(**attributes).tap { |user| (@user_ids ||= []) << user.id }
  end

  def connection_for(user, credential)
    ApplicationCable::Connection.allocate.tap do |connection|
      connection.current_user = user
      connection.instance_variable_set(:@credential_password_digest, user.password_digest)
      connection.instance_variable_set(:@credential, credential)
      connection.define_singleton_method(:transmit) { |data, via: nil| (@transmissions ||= []) << data }
      connection.define_singleton_method(:close) { |reason: nil, reconnect: true| }
      connection.define_singleton_method(:transmissions) { @transmissions ||= [] }
    end
  end

  def attempt_delivery(connection)
    ApplicationCable::Channel.new(connection, "credential-fence", {}).transmit({ "event" => "protected" })
  end

  def assert_revocation_waits_for_handoff(user:, credential:, blocked_sql:, &revoke)
    skip "MySQL row locking is required" unless ActiveRecord::Base.connection.adapter_name == "Mysql2"

    connection = connection_for(user, credential)
    handoff_ready = Queue.new
    release_handoff = Queue.new
    order = Queue.new
    connection.define_singleton_method(:transmit) do |_data, via: nil|
      2.times { handoff_ready << true }
      release_handoff.pop
      order << :handoff
    end

    run_concurrent_writers([
      ->(barrier) { barrier.wait(:check_revoke_handoff); attempt_delivery(connection) },
      lambda do |barrier|
        barrier.wait(:check_revoke_handoff)
        handoff_ready.pop
        revoke.call
        order << :revoked
      end,
      lambda do |barrier|
        barrier.wait(:check_revoke_handoff)
        handoff_ready.pop
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
        loop do
          processlist = ActiveRecord::Base.connection.select_all("SHOW FULL PROCESSLIST")
          break if processlist.any? { |row| row.fetch("Info", "").to_s.match?(blocked_sql) }
          raise "revocation did not wait on the delivery fence" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          Thread.pass
        end
        release_handoff << true
      end
    ], timeout: 90, barrier_timeout: 60) do
      expect(2.times.map { order.pop }).to eq([ :handoff, :revoked ])
    end
  ensure
    release_handoff << true if release_handoff
  end

  it "rejects delivery after a concurrent session revocation completes" do
    user = create_user
    session = user.sessions.create!
    connection = connection_for(user, ApplicationCable::Connection::SessionCredential.new(session))
    accepted = nil
    revoked = Queue.new

    run_concurrent_writers([
      ->(barrier) { barrier.wait(:revocation_and_delivery); session.destroy!; revoked << true },
      ->(barrier) { barrier.wait(:revocation_and_delivery); revoked.pop; accepted = attempt_delivery(connection) }
    ], timeout: 60, barrier_timeout: 60) do
      expect(accepted).to be_falsey
      expect(connection.transmissions).not_to include("event" => "protected")
    end
  end

  it "rejects delivery after a concurrent token revocation completes" do
    token = "syrus_realtime_conformance_#{SecureRandom.hex(8)}"
    user = create_user(api_token: token)
    connection = connection_for(user, ApplicationCable::Connection::ApiTokenCredential.new(token))
    accepted = nil
    revoked = Queue.new

    run_concurrent_writers([
      ->(barrier) { barrier.wait(:revocation_and_delivery); user.revoke_api_token!; revoked << true },
      ->(barrier) { barrier.wait(:revocation_and_delivery); revoked.pop; accepted = attempt_delivery(connection) }
    ], timeout: 60, barrier_timeout: 60) do
      expect(accepted).to be_falsey
      expect(connection.transmissions).not_to include("event" => "protected")
    end
  end

  it "serializes named token destruction between the credential check and hand-off" do
    user = create_user
    token = user.user_api_tokens.build(name: "Laptop")

    assert_revocation_waits_for_handoff(
      user:,
      credential: ApplicationCable::Connection::ApiTokenCredential.new(token.issue!),
      blocked_sql: /DELETE FROM [`"]user_api_tokens[`"]/
    ) { token.destroy! }
  end

  it "serializes session destruction between the credential check and hand-off" do
    user = create_user
    session = user.sessions.create!

    assert_revocation_waits_for_handoff(
      user:,
      credential: ApplicationCable::Connection::SessionCredential.new(session),
      blocked_sql: /DELETE FROM [`\"]sessions[`\"]/
    ) { session.destroy! }
  end

  it "serializes token revocation between the credential check and hand-off" do
    token = "syrus_realtime_lock_conformance_#{SecureRandom.hex(8)}"
    user = create_user(api_token: token)

    assert_revocation_waits_for_handoff(
      user:,
      credential: ApplicationCable::Connection::ApiTokenCredential.new(token),
      blocked_sql: /UPDATE [`\"]users[`\"]/
    ) { user.revoke_api_token! }
  end
end
