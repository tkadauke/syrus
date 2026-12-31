require "rails_helper"

RSpec.describe ChatScopedEventDeliveryReconcilerJob do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:chat) { ChatSession.create!(user: user) }

  def associate(job, repository, slug)
    chat.update!(repository: repository)
    ChatProposal.create!(chat_session: chat, repository: repository, job: job, kind: "job",
      state: "confirmed", slug: slug, title: slug.humanize, body: "Implement it", confirmed_at: Time.current)
  end

  it "recovers a meaningful transition whose callback publication raised" do
    repository = Factories.repository(user: user)
    job = Factories.job_record(user: user, repository: repository, state: "running")
    associate(job, repository, "recover-outcome")
    allow(ChatWorkEvents).to receive(:publish!).and_raise(ActiveRecord::ConnectionFailed, "publication failed")

    job.mark_implemented!
    job.save!
    transition = StateTransition.for_subject(job).where(to_state: "implemented").sole
    expect(ChatScopedEvent.where(dedupe_key: "job-transition:#{transition.id}")).to be_empty

    allow(ChatWorkEvents).to receive(:publish!).and_call_original
    described_class.perform_now

    expect(ChatScopedEvent.where(dedupe_key: "job-transition:#{transition.id}").sole)
      .to have_attributes(job: job, source_kind: "job_implemented", delivery_state: "enqueued")
    expect(Syrus::Metrics.counter(:syrus_chat_job_outcomes_recovered_total).samples.sum(&:last)).to be >= 1
  end

  it "recovers a landing unit before its missing member outcomes" do
    repository = Factories.repository(user: user)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    member_job = Factories.job_record(user: user, repository: repository, epic: epic, state: "closed",
      closure_reason: "pr_merged", landed_sha: "integration-sha")
    associate(member_job, repository, "recover-landing-unit")
    train = MergeTrain.create!(repository: repository, epic: epic, base_branch: "main", state: "succeeded",
      integration_sha: "integration-sha", finished_at: Time.current)
    MergeTrainMember.create!(merge_train: train, job: member_job, position: 0, state: "merged")
    transition = StateTransition.create!(subject: member_job, from_state: "landing", to_state: "closed",
      source: "system", event_name: "close")

    expect(ChatScopedEvent.where(chat_session: chat)).to be_empty

    described_class.perform_now

    expect(chat.scoped_events.pluck(:source_kind)).to eq([ ChatLandingUnitOutcome::EPIC_KIND ])
    expect(chat.scoped_events.sole.dedupe_key).to eq(
      ChatLandingUnitOutcome.dedupe_key(merge_train_id: train.id, integration_sha: train.integration_sha)
    )
    expect(chat.scoped_events.where(dedupe_key: "job-transition:#{transition.id}")).to be_empty
    expect(ChatWakeup.where(chat_session: chat).count).to eq(1)
  end

  it "does not republish landing units whose recipient set is complete" do
    repository = Factories.repository(user: user)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    member_job = Factories.job_record(user: user, repository: repository, epic: epic, state: "closed",
      closure_reason: "pr_merged", landed_sha: "integration-sha")
    associate(member_job, repository, "complete-landing-unit")
    train = MergeTrain.create!(repository: repository, epic: epic, base_branch: "main", state: "succeeded",
      integration_sha: "integration-sha", finished_at: Time.current)
    MergeTrainMember.create!(merge_train: train, job: member_job, position: 0, state: "merged")
    ChatLandingUnitOutcome.publish!(merge_train: train, integration_sha: train.integration_sha, unresolved_members: [])
    allow(ChatLandingUnitOutcome).to receive(:publish!).and_call_original

    described_class.perform_now

    expect(ChatLandingUnitOutcome).not_to have_received(:publish!)
    expect(chat.scoped_events.where(source_kind: ChatLandingUnitOutcome::EPIC_KIND).count).to eq(1)
  end

  it "creates one event when reconciliation races successful publication" do
    repository = Factories.repository(user: user)
    job = Factories.job_record(user: user, repository: repository, state: "implemented")
    associate(job, repository, "concurrent-outcome")
    transition = StateTransition.create!(subject: job, from_state: "running", to_state: "implemented",
      source: "aasm", event_name: "mark_implemented")
    original = ChatJobOutcome.method(:publish!)
    raced = false
    allow(ChatJobOutcome).to receive(:publish!) do |**args|
      original.call(**args) unless raced
      raced = true
      original.call(**args)
    end

    described_class.perform_now

    expect(ChatScopedEvent.where(dedupe_key: "job-transition:#{transition.id}").count).to eq(1)
    expect(ChatWakeup.where(chat_session: chat).count).to eq(1)
  end

  it "never publishes routine transitions" do
    repository = Factories.repository(user: user)
    job = Factories.job_record(user: user, repository: repository, state: "running")
    associate(job, repository, "routine-outcome")
    transition = StateTransition.create!(subject: job, from_state: "queued", to_state: "running",
      source: "aasm", event_name: "start")

    described_class.perform_now

    expect(ChatScopedEvent.where(dedupe_key: "job-transition:#{transition.id}")).to be_empty
  end

  it "continues recovering and delivering events after one outcome recovery fails" do
    repository = Factories.repository(user: user)
    failed_job = Factories.job_record(user: user, repository: repository, state: "implemented")
    recovered_job = Factories.job_record(user: user, repository: repository, state: "implemented")
    associate(failed_job, repository, "failed-recovery")
    associate(recovered_job, repository, "continued-recovery")
    failed_transition = StateTransition.create!(subject: failed_job, from_state: "running", to_state: "implemented",
      source: "aasm", event_name: "mark_implemented")
    recovered_transition = StateTransition.create!(subject: recovered_job, from_state: "running", to_state: "implemented",
      source: "aasm", event_name: "mark_implemented")
    pending_event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 13 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")
    allow(ChatJobOutcome).to receive(:publish!).and_wrap_original do |method, **args|
      raise ActiveRecord::ConnectionFailed, "publication failed" if args.fetch(:transition) == failed_transition

      method.call(**args)
    end

    expect(Rails.logger).to receive(:error).with(
      /job outcome recovery failed job_id=#{failed_job.id} transition_id=#{failed_transition.id}/
    )

    described_class.perform_now

    expect(ChatScopedEvent.where(dedupe_key: "job-transition:#{recovered_transition.id}").count).to eq(1)
    expect(pending_event.reload.delivery_state).to eq("enqueued")
  end

  it "recreates one missing deterministic wakeup and remains idempotent" do
    event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 9 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")

    2.times { described_class.perform_now }

    expect(event.reload).to have_attributes(delivery_state: "enqueued", chat_wakeup_id: ChatWakeup.sole.id)
    expect(ChatWakeup.count).to eq(1)
  end

  it "passes preloaded delivery associations through reconciliation" do
    event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 10 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")
    allow(ChatDeterministicEventDelivery).to receive(:enqueue!).and_wrap_original do |method, scoped_event|
      expect(scoped_event.association(:chat_session)).to be_loaded
      expect(scoped_event.association(:chat_wakeup)).to be_loaded
      expect(scoped_event.chat_session.association(:user)).to be_loaded
      method.call(scoped_event)
    end

    described_class.perform_now

    expect(event.reload.delivery_state).to eq("enqueued")
  end

  it "leaves dismissed and visibly delivered events alone" do
    dismissed = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 1 },
      delivery_kind: "deterministic", delivery_state: "dismissed", evaluator_state: "completed",
      dismissed_at: Time.current, dismissal_reason: "Already known")
    delivered = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_landed", payload: { "job_id" => 1 },
      delivery_kind: "deterministic", delivery_state: "delivered", evaluator_state: "completed",
      delivered_at: Time.current)

    described_class.perform_now

    expect([ dismissed.reload.delivery_state, delivered.reload.delivery_state ]).to eq(%w[dismissed delivered])
    expect(ChatWakeup.count).to eq(0)
  end

  it "turns delivery to a deleted chat into a safe terminal dismissal" do
    event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 2 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")
    chat.update!(deleted_at: Time.current)

    described_class.perform_now

    expect(event.reload).to have_attributes(delivery_state: "dismissed", dismissal_reason: "Originating chat was deleted.")
    expect(ChatWakeup.count).to eq(0)
  end

  it "does not overwrite a concurrent successful enqueue while recording a failure" do
    event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 11 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")
    delivery = ChatDeterministicEventDelivery.new(event)
    failure = ActiveRecord::ConnectionFailed.new("transient failure")
    allow(chat.wakeups).to receive(:create!).and_raise(failure)
    allow(delivery).to receive(:record_delivery_failure!).and_wrap_original do |method, error|
      wakeup = ChatWakeup.create!(chat_session: chat, user: user, prompt: "Concurrent delivery", fire_at: Time.current)
      event.update!(delivery_state: "enqueued", chat_wakeup: wakeup)
      method.call(error)
    end

    expect { delivery.enqueue! }.to raise_error(ActiveRecord::ConnectionFailed) { |error| expect(error).to equal(failure) }
    expect(event.reload).to have_attributes(delivery_state: "enqueued", delivery_error: nil)

    described_class.perform_now

    expect(ChatWakeup.count).to eq(1)
  end

  it "records an uncontested enqueue failure for reconciliation" do
    event = ChatScopedEvent.create!(chat_session: chat, source_kind: "job_failed", payload: { "job_id" => 12 },
      delivery_kind: "deterministic", delivery_state: "pending", evaluator_state: "completed")
    failure = ActiveRecord::ConnectionFailed.new("transient failure")
    allow(chat.wakeups).to receive(:create!).and_raise(failure)

    expect { ChatDeterministicEventDelivery.enqueue!(event) }
      .to raise_error(ActiveRecord::ConnectionFailed) { |error| expect(error).to equal(failure) }
    expect(event.reload).to have_attributes(delivery_state: "failed", delivery_error: failure.message)
  end
end
