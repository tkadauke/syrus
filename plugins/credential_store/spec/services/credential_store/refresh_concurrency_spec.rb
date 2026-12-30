require "rails_helper"

RSpec.describe "Credential Store refresh concurrency" do
  self.use_transactional_tests = false

  before do
    skip "MySQL row locking is required" unless ActiveRecord::Base.connection.adapter_name == "Mysql2"

    @user = Factories.user
    @credential = CredentialStore::Credential.create!(
      name: "OAuth payload",
      credential_type: "k8s_cluster.kubeconfig",
      scope_type: "user",
      scope_id: @user.id,
      created_by: @user,
      owner_user: @user,
      payload: "0"
    )
  end

  after do
    next unless @credential

    @credential.access_events.delete_all
    @credential.update_columns(revoked_at: Time.current)
    complete_memory_offboarding!(@user)
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "serializes concurrent refresh callbacks against the latest payload" do
    first_entered = Queue.new
    release_first = Queue.new
    first = lambda do |_barrier|
      CredentialStore::Broker.refresh_credential!(credential: @credential.id, plugin_name: "k8s_cluster", purpose: "refresh") do |payload|
        first_entered << true
        raise "second refresh never checked the lock" unless release_first.pop(timeout: 60)

        (payload.to_i + 1).to_s
      end
    end
    second = lambda do |_barrier|
      raise "first refresh never entered" unless first_entered.pop(timeout: 60)

      # NOWAIT reports contention immediately on MySQL (3572) and MariaDB (1205).
      begin
        CredentialStore::Credential.transaction do
          CredentialStore::Credential.lock("FOR UPDATE NOWAIT").find(@credential.id)
        end
        raise "first refresh did not hold the credential row lock"
      rescue ActiveRecord::StatementInvalid => error
        raise unless [ 3572, 1205 ].include?(error.cause.error_number)
      ensure
        release_first << true
      end
      CredentialStore::Broker.refresh_credential!(credential: @credential.id, plugin_name: "k8s_cluster", purpose: "refresh") do |payload|
        (payload.to_i + 1).to_s
      end
    end

    run_concurrent_writers([ first, second ], timeout: 120)
    expect(@credential.reload.payload).to eq("2")
    expect(@credential.access_events.where(action: "refresh").count).to eq(2)
  end
end
