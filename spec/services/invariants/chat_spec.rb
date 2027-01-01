require "rails_helper"

RSpec.describe "Chat invariants" do
  let(:now) { Time.current.change(usec: 0) }
  let(:chat) { ChatSession.create!(user: Factories.user) }

  it "leaves unrelated chat state out of job-scoped evaluations" do
    chat.update!(turn_in_flight: true, last_message_at: now - 1.hour)
    chat.wakeups.create!(user: chat.user, prompt: "Wake up", fire_at: now - 1.hour)
    report = Invariants.evaluate(now:, scope: Invariants::Scope.for_jobs([]),
      only: %w[unowned_chat_busy_flags overdue_chat_wakeups])
    expect(report).to be_ok
  end

  describe "unowned_chat_busy_flags" do
    subject(:violations) { Invariants.fetch(:unowned_chat_busy_flags).call(now:) }

    before do
      ensure_solid_queue_test_tables!
      chat.update!(turn_in_flight: true, last_message_at: now - 16.minutes)
    end

    it "reports a busy chat with neither a claim nor a turn job" do
      expect(violations.sole).to have_attributes(
        severity: "critical", subject_type: "ChatSession", subject_id: chat.id,
        since: chat.last_message_at, affected_ids: { "chat_session_ids" => [ chat.id ] }
      )
    end

    it "allows time for a new message to acquire a turn even on an old chat" do
      chat.update_columns(last_message_at: now - 14.minutes, updated_at: now - 1.day)
      expect(violations).to be_empty
    end

    it "ignores a claimed turn" do
      message = chat.messages.create!(role: "system", content: { text: "Wake up" }, created_at: now - 1.hour)
      chat.begin_turn_for!(message)
      expect(violations).to be_empty
    end

    it "ignores a queued turn for this chat but not one for another chat" do
      other = ChatSession.create!(user: chat.user, turn_in_flight: true, last_message_at: now - 1.hour)
      job = SolidQueue::Job.create!(class_name: "ChatTurnJob", queue_name: "chat",
        arguments: { "arguments" => [ chat.id, 123 ] })
      SolidQueue::ReadyExecution.create!(job:, queue_name: "chat", priority: 0)
      expect(violations.map(&:subject_id)).to eq([ other.id ])
    end

    it "ignores an idle chat" do
      chat.update!(turn_in_flight: false)
      expect(violations).to be_empty
    end

    it "uses the last update when no message timestamp was recorded" do
      chat.update_columns(last_message_at: nil, updated_at: now - 16.minutes)
      expect(violations.sole.since).to eq(chat.updated_at)
    end
  end

  describe "overdue_chat_wakeups" do
    subject(:violations) { Invariants.fetch(:overdue_chat_wakeups).call(now:) }

    def wakeup(at, **attributes)
      chat.wakeups.create!(user: chat.user, prompt: "Wake up", fire_at: at, **attributes)
    end

    it "reports the original due time and retry even when the retry is in the future" do
      late = wakeup(now - 31.minutes, fire_retry_at: now + 30.seconds)
      expect(violations.sole).to have_attributes(
        severity: "warning", subject_type: "ChatWakeup", subject_id: late.id, since: late.fire_at,
        affected_ids: { "chat_session_ids" => [ chat.id ], "chat_wakeup_ids" => [ late.id ] },
        details: include("chat_session_id" => chat.id, "fire_at" => late.fire_at.iso8601,
                         "fire_retry_at" => late.fire_retry_at.iso8601)
      )
      %i[en de la].each do |locale|
        I18n.with_locale(locale) do
          expect(violations.sole.message).to include(chat.id.to_s, late.fire_at.iso8601, late.fire_retry_at.iso8601)
        end
      end
    end

    it "also reports a missed wakeup with no retry" do
      wakeup(now - 1.hour)
      expect(violations.sole.details).to include("fire_retry_at" => nil)
    end

    it "allows up to thirty minutes past the due time" do
      wakeup(now - 30.minutes)
      expect(violations).to be_empty
    end

    it "ignores future and completed wakeups" do
      wakeup(now + 1.minute)
      wakeup(now - 1.hour, state: :fired)
      wakeup(now - 1.hour, state: :cancelled)
      expect(violations).to be_empty
    end
  end
end
