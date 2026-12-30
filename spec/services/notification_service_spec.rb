require "rails_helper"

RSpec.describe NotificationService do
  describe ".create_for" do
    it "creates a notification for an existing user" do
      user = Factories.user
      job = Factories.job_record(user: user)

      allow(ActionCable.server).to receive(:broadcast)

      notification = described_class.create_for(
        user: user,
        kind: "job_failed",
        job: job,
        pr_url: "https://github.com/acme/widgets/pull/1",
        body: "JOB-1 failed after repeated retries"
      )

      expect(notification).to have_attributes(
        user: user,
        kind: "job_failed",
        job: job,
        pr_url: "https://github.com/acme/widgets/pull/1",
        body: "JOB-1 failed after repeated retries"
      )
      expect(ActionCable.server).to have_received(:broadcast).with(
        AppUserChannel.broadcasting_for(user),
        hash_including(
          v: ApiVersion::CURRENT,
          type: "notification_created",
          unread_count: 1,
          payload: hash_including(
            unread_count: 1,
            notification: hash_including(
              kind: "job_failed",
              body: "JOB-1 failed after repeated retries"
            )
          )
        )
      )
    end

    it "includes a chat mention target in persisted and broadcast payloads" do
      user = Factories.user
      allow(ActionCable.server).to receive(:broadcast)

      notification = described_class.create_for(
        user: user,
        kind: "chat_mention",
        body: "Maya mentioned you in a chat.",
        target_path: "/chats/12#message-34",
        dedupe_key: "chat-mention:message:34:user:#{user.id}"
      )

      expect(notification.target_path).to eq("/chats/12#message-34")
      expect(ActionCable.server).to have_received(:broadcast).with(
        AppUserChannel.broadcasting_for(user),
        hash_including(payload: hash_including(notification: hash_including(target_path: "/chats/12#message-34")))
      )
    end

    it "publishes a chat work event to the ordinary chat that originated the Job" do
      user = Factories.user
      job = Factories.job_record(user: user)
      chat = ChatSession.create!(user: user, repository: job.repository)
      ChatProposal.create!(
        chat_session: chat,
        repository: job.repository,
        slug: "originated-job",
        title: "Originated job",
        body: "Body",
        kind: "job",
        state: "confirmed",
        job: job,
        confirmed_at: Time.current,
        filed_at: Time.current
      )
      allow(ActionCable.server).to receive(:broadcast)

      described_class.create_for(
        user: user,
        kind: "job_failed",
        job: job,
        pr_url: "https://github.com/acme/widgets/pull/1",
        body: "JOB-1 failed after repeated retries"
      )

      event = chat.scoped_events.last
      expect(event.payload).to include(
        "kind" => "job_failed",
        "severity" => "critical",
        "summary" => "JOB-1 failed after repeated retries"
      )
      expect(event.payload["details"]).to include(
        "notification_kind" => "job_failed",
        "job_id" => job.id,
        "pr_url" => "https://github.com/acme/widgets/pull/1"
      )
    end

    it "rejects unknown notification kinds" do
      expect {
        described_class.create_for(user: Factories.user, kind: "unknown", body: "Nope")
      }.to raise_error(ArgumentError)
    end

    it "short-circuits when the user does not exist" do
      user = Factories.user
      complete_memory_offboarding!(user)
      allow(ActionCable.server).to receive(:broadcast)

      expect {
        expect(described_class.create_for(user: user, kind: "job_failed", body: "Skipped")).to be_nil
      }.not_to change(Notification, :count)
      expect(ActionCable.server).not_to have_received(:broadcast)
    end

    it "skips notification creation when the user disabled that kind" do
      user = Factories.user(notification_preferences: { "job_failed" => false })
      allow(ActionCable.server).to receive(:broadcast)

      expect {
        expect(described_class.create_for(user: user, kind: "job_failed", body: "Skipped")).to be_nil
      }.not_to change(Notification, :count)
      expect(ActionCable.server).not_to have_received(:broadcast)
    end

    it "suppresses duplicate in-app notifications for the same persisted dedupe identity" do
      user = Factories.user
      repository = Factories.repository(user: user)
      allow(ActionCable.server).to receive(:broadcast)

      first = described_class.create_for(
        user: user,
        kind: "main_broken",
        repository: repository,
        body: "Main branch broken",
        dedupe_key: "main_broken:sha=abc123:signals=CI"
      )

      expect(first).to be_persisted
      expect {
        expect(
          described_class.create_for(
            user: user,
            kind: "main_broken",
            repository: repository,
            body: "Main branch broken",
            dedupe_key: "main_broken:sha=abc123:signals=CI"
          )
        ).to be_nil
      }.not_to change(Notification, :count)
      expect(ActionCable.server).to have_received(:broadcast).once
    end

    it "creates a new notification when the persisted dedupe identity changes" do
      user = Factories.user
      repository = Factories.repository(user: user)
      allow(ActionCable.server).to receive(:broadcast)

      described_class.create_for(
        user: user,
        kind: "main_broken",
        repository: repository,
        body: "Main branch broken at one SHA",
        dedupe_key: "main_broken:sha=abc123:signals=CI"
      )

      expect {
        described_class.create_for(
          user: user,
          kind: "main_broken",
          repository: repository,
          body: "Main branch broken at another SHA",
          dedupe_key: "main_broken:sha=def456:signals=CI"
        )
      }.to change(Notification, :count).by(1)
      expect(ActionCable.server).to have_received(:broadcast).twice
    end
  end

  describe "chat work events" do
    let(:user) { Factories.user }
    let(:job) { Factories.job_record(user: user, repository: Factories.repository(user: user)) }

    let(:chat) { ChatSession.create!(user: user, repository: job.repository) }
    let(:events) { ChatScopedEvent.where(chat_session: chat, job: job) }

    before do
      ChatProposal.create!(chat_session: chat, repository: job.repository, slug: "originated-job",
        title: "Originated job", body: "Body", kind: "job", state: "confirmed", job: job,
        confirmed_at: Time.current, filed_at: Time.current)
    end

    it "publishes an event for a kind someone may have to act on" do
      described_class.create_for(user: user, kind: "job_failed", job: job, body: "failed")

      expect(events).to exist(source_kind: "job_failed")
    end

    it "uses the causal transition identity for a deterministic Job outcome" do
      allow(job).to receive(:last_recorded_state_transition_id).and_return(42)

      described_class.create_for(user: user, kind: "job_failed", job: job, body: "failed")

      expect(events).to exist(source_kind: "job_failed", dedupe_key: "job-transition:42", delivery_kind: "deterministic")
    end

    it "publishes an event for widened success-completion kinds" do
      %w[job_implemented pr_merged epic_completed main_recovered].each do |kind|
        described_class.create_for(user: user, kind: kind, job: job, body: "#{kind} happened")

        expect(events).to exist(source_kind: kind)
      end
    end

    it "does not publish a chat work event for routine progress kinds" do
      expect {
        described_class.create_for(user: user, kind: "pr_comment_addressed", job: job, body: "addressed")
        described_class.create_for(user: user, kind: "external_pr_feedback", job: job, body: "feedback")
      }.not_to change(events, :count)
    end

    # The user still sees them; they just are not chat work events.
    it "still creates the notification for a kind it does not publish" do
      expect { described_class.create_for(user: user, kind: "pr_comment_addressed", job: job, body: "addressed") }
        .to change(Notification, :count).by(1)
    end
  end
end
