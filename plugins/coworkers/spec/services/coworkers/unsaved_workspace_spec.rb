require "rails_helper"
RSpec.describe Coworkers::UnsavedWorkspace do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:coworker) { Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-unsaved", workspace_repo: repository.remote_url) }
  let_it_be(:chat) { ChatSession.create!(user: owner, repository:, title: "Maya") }
  let!(:link) { Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main") }
  let(:sleeper) { class_double(Kernel, sleep: nil) }
  let(:service) { described_class.new(chat, sleeper:) }
  let(:transient_error) { GitRunner::GitError.new([ "push" ], 1, "fatal: unable to access 'https://example.test/': The requested URL returned error: 503", kind: :transport_transient) }
  def attempt(&block) = service.attempt(branch: "coworkers/chat/1-2", path: "/tmp/preserved", operation: "chat_branch", &block)

  it "retries transient failure and clears state after success" do
    calls = 0
    expect(attempt { calls += 1; raise transient_error if calls == 1; :merged }).to eq(:merged)
    expect(link.reload).not_to be_unsaved_workspace
  end
  it "does not promise automatic retry for permanent failures" do
    expect {
      expect(attempt { raise GitRunner::GitError.new([ "push", "--porcelain" ], 1, "!\trefs/heads/x:refs/heads/x\t[remote rejected] (protected branch hook declined)") }).to eq(:unsaved)
    }.not_to have_enqueued_job(Coworkers::WorkspaceSaveRetryJob)
    expect(chat.messages.last.content.fetch("text")).to include(I18n.t("api.coworkers.needs_attention"))
  end
  it "does not treat a 5xx-looking number in git progress output as transient" do
    progress = "Writing objects: 100% (523/523), done.\n!\trefs/heads/x:refs/heads/x\t[remote rejected] (protected branch)"
    expect {
      expect(attempt { raise GitRunner::GitError.new([ "push", "--porcelain" ], 1, progress) }).to eq(:unsaved)
    }.not_to have_enqueued_job(Coworkers::WorkspaceSaveRetryJob)
    expect(link.reload.unsaved_workspace_failure_kind).to eq("permanent")
  end
  it "counts each workspace push failure by handle and bounded failure kind" do
    allow(Syrus::Metrics).to receive(:registry).and_return(Syrus::Metrics::Registry.new)
    Syrus::Metrics.declare_plugin("coworkers") do
      counter :workspace_push_failures_total, tags: %i[coworker kind]
    end

    attempt { raise GitRunner::GitError.new([ "push", "--porcelain" ], 1, "!\trefs/heads/x:refs/heads/x\t[remote rejected] (protected branch hook declined)") }

    counter = Syrus::Metrics.counter(:syrus_coworkers_workspace_push_failures_total)
    expect(counter.samples).to contain_exactly([ { coworker: coworker.handle, kind: "permanent" }, 1 ])
  end
  it "preserves state on conflict" do
    link.update!(unsaved_workspace_branch: "coworkers/chat/1-2", unsaved_workspace_operation: "chat_branch")
    expect(attempt { :conflict }).to eq(:conflict)
    expect(link.reload).to be_unsaved_workspace
    expect(chat.messages).to be_empty
  end
  it "invalidates a delayed retry when manual retry replaces it" do
    link.update!(unsaved_workspace_branch: "coworkers/chat/1-2", unsaved_workspace_operation: "chat_branch",
      unsaved_workspace_retry_scheduled_at: Time.current, unsaved_workspace_retry_token: "old-token")
    expect { service.schedule_manual_retry! }.to have_enqueued_job(Coworkers::WorkspaceSaveRetryJob)
    expect(service.begin_retry!("old-token")).to be(false)
  end
  it "deduplicates scheduled retries and updates one notice" do
    failures = 0
    expect {
      2.times do
        attempt do
          failures += 1
          raise transient_error
        end
      end
    }.to have_enqueued_job(Coworkers::WorkspaceSaveRetryJob).with(link.id, anything).once
    expect(link.reload.unsaved_workspace_attempt_count).to eq(failures)
    expect(chat.messages.sole.content.fetch("coworker_unsaved_workspace")).to eq(link.unsaved_workspace_json.as_json)
  end

  it "stops transient retries at the durable cap" do
    link.update!(unsaved_workspace_attempt_count: described_class::RETRY_CAP - 1)
    expect {
      expect(attempt { raise transient_error }).to eq(:unsaved)
    }.not_to have_enqueued_job(Coworkers::WorkspaceSaveRetryJob)
    expect(link.reload.unsaved_workspace_attempt_count).to eq(described_class::RETRY_CAP)
    expect(link.unsaved_workspace_retry_exhausted_at).to be_present
    expect(sleeper).not_to have_received(:sleep)
  end
end
