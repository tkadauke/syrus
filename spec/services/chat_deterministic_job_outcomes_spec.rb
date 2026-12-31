require "rails_helper"

RSpec.describe "deterministic Job outcome chat delivery" do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "queued") }

  def associate(chat, slug)
    ChatProposal.create!(chat_session: chat, repository: repository, job: job, kind: "job",
      state: "confirmed", slug: slug, title: slug.humanize, body: "Implement it", confirmed_at: Time.current)
  end

  before { clear_enqueued_jobs }

  it "persists deterministic classification with the initial event insert" do
    chat = ChatSession.create!(user: user, repository: repository)
    event = ChatScopedEvent.record!(
      chat_session: chat,
      source_kind: "job_implemented",
      payload: { "job_id" => job.id },
      job: job,
      delivery_kind: "deterministic",
      evaluator_state: "completed",
      evaluator_result: { "decision" => "live_agent" },
      evaluated_at: Time.current
    )

    expect(event).to have_attributes(
      delivery_kind: "deterministic",
      evaluator_state: "completed",
      evaluator_result: { "decision" => "live_agent" }
    )
  end

  it "routes implemented directly to every confirmed proposal chat without evaluator suppression" do
    chats = [ ChatSession.create!(user: user, repository: repository), ChatSession.create!(user: user, repository: repository) ]
    chats.each_with_index { |chat, index| associate(chat, "proposal-#{index}") }
    allow(ChatEventEvaluator).to receive(:new).and_raise("must not evaluate deterministic outcomes")

    job.mark_implemented!
    job.save!

    events = ChatScopedEvent.where(job: job)
    expect(events.count).to eq(2)
    expect(events).to all(have_attributes(source_kind: "job_implemented", delivery_kind: "deterministic", delivery_state: "enqueued"))
    expect(ChatScopedEventEvaluatorJob).not_to have_been_enqueued
    expect(ChatWakeup.count).to eq(2)
  end

  it "classifies landing success, landing failure, implementation failure, and abnormal closure" do
    transition = ->(from, to) { StateTransition.new(subject: job, from_state: from, to_state: to, source: "aasm", event_name: "test") }

    job.assign_attributes(state: "closed", closure_reason: "pr_merged")
    expect(ChatJobOutcome.for(job: job, transition: transition.call("landing", "closed")).kind).to eq("job_landed")

    job.assign_attributes(state: "implemented", closure_reason: nil, landing_failure_reason: "checks regressed", landing_failure_code: "checks_failed")
    expect(ChatJobOutcome.for(job: job, transition: transition.call("landing", "implemented")).kind).to eq("job_landing_failed")

    job.assign_attributes(state: "failed", landing_failure_reason: nil)
    expect(ChatJobOutcome.for(job: job, transition: transition.call("running", "failed")).kind).to eq("job_failed")

    job.assign_attributes(state: "closed", closure_reason: "cancelled")
    expect(ChatJobOutcome.for(job: job, transition: transition.call("running", "closed")).kind).to eq("job_closed_abnormally")
  end

  it "excludes routine progress transitions" do
    %w[needs_triage triaging queued running approved landing].each do |state|
      transition = StateTransition.new(subject: job, from_state: "queued", to_state: state, source: "aasm", event_name: "test")
      job.state = state
      expect(ChatJobOutcome.for(job: job, transition: transition)).to be_nil
    end
  end

  it "deduplicates publication and reconciliation by causal transition" do
    chat = ChatSession.create!(user: user, repository: repository)
    associate(chat, "dedupe-outcome")
    transition = StateTransition.create!(subject: job, from_state: "running", to_state: "implemented", source: "aasm", event_name: "mark_implemented")
    outcome = ChatJobOutcome.for(job: job.tap { |record| record.state = "implemented" }, transition: transition)
    args = { kind: outcome.kind, severity: outcome.severity, subject: outcome.subject, repository: repository,
      job: job, summary: outcome.summary, dedupe_key: "job-transition:#{transition.id}", deterministic: true }

    2.times { ChatWorkEvents.publish!(**args) }
    ChatScopedEventDeliveryReconcilerJob.perform_now

    expect(ChatScopedEvent.count).to eq(1)
    expect(ChatWakeup.count).to eq(1)
  end

  it "deduplicates the transition notification and after-commit outcome publication" do
    chat = ChatSession.create!(user: user, repository: repository)
    associate(chat, "notification-dedupe")
    job.notify_job_implemented_on_transition = true

    job.mark_implemented!

    expect(chat.scoped_events.where(job: job).count).to eq(1)
    expect(chat.scoped_events.sole).to have_attributes(
      source_kind: "job_implemented",
      delivery_kind: "deterministic",
      delivery_state: "enqueued"
    )
    expect(ChatWakeup.where(chat_session: chat).count).to eq(1)
  end
end
