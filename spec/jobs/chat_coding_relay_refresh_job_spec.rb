require "rails_helper"
require "tmpdir"

RSpec.describe ChatCodingRelayRefreshJob do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  before do
    @previous_data_root = ENV["SYRUS_DATA_ROOT"]
    @data_root = Dir.mktmpdir("syrus-relay-refresh-data")
    ENV["SYRUS_DATA_ROOT"] = @data_root
  end

  after do
    ENV["SYRUS_DATA_ROOT"] = @previous_data_root
    FileUtils.rm_rf(@data_root) if @data_root
  end

  it "runs on the chat queue" do
    expect(described_class.new.queue_name).to eq("chat")
  end

  it "does not inspect or mutate a soft-deleted chat workspace" do
    chat_session = ChatSession.create!(user: user, repository: repository)
    chat_session.soft_delete_by!(user)
    expect(ChatWorkspace).not_to receive(:repo_path_for)

    described_class.perform_now(chat_session.id)
  end

  it "no-ops when the chat has no repository" do
    chat_session = ChatSession.create!(user: user)

    expect(ChatWorkspace).not_to receive(:refresh_relay_credentials!)

    described_class.perform_now(chat_session.id)
  end

  context "when the checkout exists on this worker's disk" do
    before { allow(ChatWorkspaceRelay).to receive(:ensure_running!).and_return("127.0.0.1:9283") }

    it "refreshes relay credentials for the attached repository" do
      chat_session = ChatSession.create!(user: user, repository: repository)
      path = ChatWorkspace.repo_path_for(chat_session, repository)
      FileUtils.mkdir_p(path.join(".git"))

      stub_request(:get, "http://127.0.0.1:9283/workspace/files")
        .with(query: { "session_id" => chat_session.id.to_s })
        .to_return(status: 200, body: { files: [] }.to_json)

      described_class.perform_now(chat_session.id)

      expect(chat_session.reload.coding_relay_refresh_status).to eq("succeeded")
      expect(chat_session.coding_relay_refresh_attempt).to eq(1)
      expect(chat_session.coding_relay_token).to be_present
      expect(WebMock).to have_requested(:get, "http://127.0.0.1:9283/workspace/files").with(
        query: { "session_id" => chat_session.id.to_s }, headers: { "Authorization" => "Bearer #{chat_session.coding_relay_token}" }
      )
    end

    it "retains a bounded failure when relay readiness cannot be read back" do
      chat_session = ChatSession.create!(user: user, repository: repository)
      FileUtils.mkdir_p(ChatWorkspace.repo_path_for(chat_session, repository).join(".git"))
      stub_request(:get, "http://127.0.0.1:9283/workspace/files")
        .with(query: { "session_id" => chat_session.id.to_s })
        .to_return(status: 503, body: {}.to_json)

      described_class.perform_now(chat_session.id)

      expect(chat_session.reload.coding_relay_refresh_status).to eq("failed")
      expect(chat_session.coding_relay_refresh_failure).to include("HTTP 503")
    end
  end

  context "when the checkout is missing on this worker's disk" do
    it "records a bounded failure without declaring workspace loss when workspace_storage_key was never recorded" do
      chat_session = ChatSession.create!(user: user, repository: repository)

      expect(ChatWorkspace).not_to receive(:refresh_relay_credentials!)
      expect(ChatWorkspace).not_to receive(:ensure_coding_checkout!)

      described_class.perform_now(chat_session.id)

      chat_session.reload
      expect(chat_session.coding_checkout_prepare_status).to be_nil
      expect(chat_session.coding_relay_refresh_status).to eq("failed")
      expect(chat_session.coding_relay_refresh_failure).to include("worker identity is unavailable")
    end

    it "records a bounded failure without declaring workspace loss when routed to a different worker" do
      chat_session = ChatSession.create!(
        user: user, repository: repository, workspace_storage_key: "some-other-worker-key"
      )

      expect(ChatWorkspace).not_to receive(:refresh_relay_credentials!)
      expect(ChatWorkspace).not_to receive(:ensure_coding_checkout!)

      described_class.perform_now(chat_session.id)

      chat_session.reload
      expect(chat_session.coding_checkout_prepare_status).to be_nil
      expect(chat_session.coding_relay_refresh_status).to eq("failed")
      expect(chat_session.coding_relay_refresh_failure).to include("worker without the checkout")
    end

    it "fails loudly instead of silently no-opping when correctly routed but the checkout is genuinely gone" do
      chat_session = ChatSession.create!(
        user: user, repository: repository, workspace_storage_key: WorkerStorageIdentity.key,
        coding_relay_address: "127.0.0.1:9283", coding_relay_token: "stale-token"
      )

      expect(ChatWorkspace).not_to receive(:refresh_relay_credentials!)
      expect(ChatWorkspace).not_to receive(:ensure_coding_checkout!)
      expect(Rails.logger).to receive(:error).with(a_string_matching(/chat #{chat_session.id}.*missing.*worker/i))

      described_class.perform_now(chat_session.id)

      chat_session.reload
      expect(chat_session.coding_checkout_prepare_status).to eq("workspace_lost")
      expect(chat_session.coding_checkout_prepare_failure).to be_present
      expect(chat_session.coding_checkout_prepare_finished_at).to be_present
      expect(chat_session.coding_relay_address).to be_nil
      expect(chat_session.coding_relay_token).to be_nil
      expect(ChatWorkspace.repo_path_for(chat_session, repository)).not_to exist
    end
  end
end
