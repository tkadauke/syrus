require "rails_helper"

# Interleaving conformance for formal/SyrusModel/PasswordReset.lean. Each
# request uses a separate connection. Both are paused at the consumer's row-lock
# boundary, after the initial token resolve, forcing the model's dangerous
# both-resolved schedule through every assignment of the two real PATCH routes.
RSpec.describe "PasswordReset model conformance", :ci_only, type: :request do
  self.use_transactional_tests = false

  class HtmlRoute
    def name = :html

    def call(session, token, password)
      session.patch Rails.application.routes.url_helpers.password_path(token),
        params: { password:, password_confirmation: password }
      URI(session.response.redirect_url).path == Rails.application.routes.url_helpers.new_session_path
    end
  end

  class ApiRoute
    def name = :api

    def call(session, token, password)
      session.patch "/api/v1/app/auth/passwords/#{token}",
        params: { password:, password_confirmation: password }, as: :json
      session.response.status == 200
    end
  end

  ROUTE_ASSIGNMENTS = [
    [ HtmlRoute.new, HtmlRoute.new ],
    [ HtmlRoute.new, ApiRoute.new ],
    [ ApiRoute.new, HtmlRoute.new ],
    [ ApiRoute.new, ApiRoute.new ]
  ].freeze

  class RecordingRemoteConnection
    attr_reader :disconnects

    def initialize(fail_disconnect:)
      @disconnects = []
      @mutex = Mutex.new
      @fail_disconnect = fail_disconnect
    end

    def disconnect(reconnect:)
      @mutex.synchronize { @disconnects << reconnect }
      raise "remote disconnect unavailable" if @fail_disconnect
    end
  end

  ROUTE_ASSIGNMENTS.product([ false, true ]).each do |routes, fail_disconnect|
    it "permits one #{routes.map(&:name).join('/')} reset and revokes every old credential when disconnect failure is #{fail_disconnect}" do
      user = Factories.user(email_address: "reset-conformance-#{SecureRandom.hex(6)}@example.com", password: "oldsecret")
      old_session = user.sessions.create!
      old_api_tokens = [ user.generate_api_token!, user.generate_api_token!("CI") ]
      expect(old_api_tokens.map { |plaintext| ApiToken.authenticate(plaintext) }).to all(be_present)
      token = user.password_reset_token
      cable_connection = ApplicationCable::Connection.allocate
      cable_connection.current_user = user
      cable_connection.instance_variable_set(:@credential_password_digest, user.password_digest)
      remote_connection = RecordingRemoteConnection.new(fail_disconnect:)
      remote_connections = instance_double(ActionCable::RemoteConnections)
      allow(ActionCable.server).to receive(:remote_connections).and_return(remote_connections)
      allow(remote_connections).to receive(:where).with(current_user: an_instance_of(User)).and_return(remote_connection)

      allow_any_instance_of(User).to receive(:with_lock).and_wrap_original do |original, *args, &block|
        Thread.current.fetch(:password_reset_barrier).wait(:before_user_lock)
        original.call(*args, &block)
      end

      successes = Array.new(2)
      callers = routes.each_with_index.map do |route, index|
        lambda do |barrier|
          Thread.current[:password_reset_barrier] = barrier
          session = ActionDispatch::Integration::Session.new(Rails.application)
          successes[index] = route.call(session, token, "newsecret-#{index}")
        ensure
          Thread.current[:password_reset_barrier] = nil
        end
      end

      run_concurrent_writers(callers, cleanup: -> { complete_memory_offboarding!(user) }) do
        user.reload
        expect(successes.count(true)).to eq(1)
        expect(User.find_by_password_reset_token(token)).to be_nil
        expect(Session.exists?(old_session.id)).to be(false)
        expect(user.api_token?).to be(false)
        expect(old_api_tokens.map { |plaintext| ApiToken.authenticate(plaintext) }).to all(be_nil)
        expect(remote_connection.disconnects).to eq([ false ])
        expect(cable_connection.credentials_current?).to be(false)

        winners = 2.times.select do |index|
          User.authenticate_by(email_address: user.email_address, password: "newsecret-#{index}")
        end
        expect(winners.size).to eq(1)
      end
    end
  end
end
