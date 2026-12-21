require "rails_helper"

RSpec.describe "Realtime credential revocation model conformance", :ci_only do
  self.use_transactional_tests = false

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

  it "rejects delivery after a concurrent session revocation completes" do
    user = Factories.user
    session = user.sessions.create!
    connection = connection_for(user, ApplicationCable::Connection::SessionCredential.new(session))
    accepted = nil
    revoked = Queue.new

    run_concurrent_writers([
      ->(barrier) { barrier.wait(:revocation_and_delivery); session.destroy!; revoked << true },
      ->(barrier) { barrier.wait(:revocation_and_delivery); revoked.pop; accepted = attempt_delivery(connection) }
    ]) do
      expect(accepted).to be_falsey
      expect(connection.transmissions).not_to include("event" => "protected")
    end
  end

  it "rejects delivery after a concurrent token revocation completes" do
    token = "syrus_realtime_conformance"
    user = Factories.user(api_token: token)
    connection = connection_for(user, ApplicationCable::Connection::ApiTokenCredential.new(token))
    accepted = nil
    revoked = Queue.new

    run_concurrent_writers([
      ->(barrier) { barrier.wait(:revocation_and_delivery); user.revoke_api_token!; revoked << true },
      ->(barrier) { barrier.wait(:revocation_and_delivery); revoked.pop; accepted = attempt_delivery(connection) }
    ]) do
      expect(accepted).to be_falsey
      expect(connection.transmissions).not_to include("event" => "protected")
    end
  end
end
