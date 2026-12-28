class ChatScopedEventDeliveryReconcilerJob < ApplicationJob
  RECOVERY_WINDOW = 7.days
  RECOVERY_BATCH_SIZE = 100

  Syrus::Metrics.declare do
    counter :chat_job_outcomes_recovered_total,
      comment: "Meaningful Job transitions whose missing chat outcome event was recovered"
  end

  queue_as :low_priority_maintenance

  def perform
    recover_missing_landing_unit_outcomes
    recover_missing_job_outcomes

    ChatScopedEvent.includes(:chat_wakeup, chat_session: :user)
      .where(delivery_kind: "deterministic", delivery_state: %w[pending enqueued failed])
      .where("created_at >= ?", RECOVERY_WINDOW.ago)
      .order(:id)
      .limit(100)
      .find_each { |event| ChatDeterministicEventDelivery.enqueue!(event) }
  end

  private

  def recover_missing_landing_unit_outcomes
    recent_landed_trains.find_each(batch_size: RECOVERY_BATCH_SIZE) do |train|
      next if ChatLandingUnitOutcome.complete?(merge_train: train, integration_sha: train.integration_sha)

      ChatLandingUnitOutcome.publish!(
        merge_train: train,
        integration_sha: train.integration_sha,
        unresolved_members: train.members.reject { |member| member.state == "merged" }
      )
    rescue StandardError => error
      Rails.logger.error(
        "[ChatScopedEventDeliveryReconcilerJob] landing unit outcome recovery failed " \
          "merge_train_id=#{train.id}: #{error.class}: #{error.message}"
      )
    end
  end

  def recover_missing_job_outcomes
    recovered = 0
    recent_job_transitions.find_each(batch_size: RECOVERY_BATCH_SIZE) do |transition|
      job = transition.subject
      recovered += 1 if ChatJobOutcome.publish!(job:, transition:).any?
    rescue StandardError => error
      Rails.logger.error(
        "[ChatScopedEventDeliveryReconcilerJob] job outcome recovery failed " \
          "job_id=#{job.id} transition_id=#{transition.id}: #{error.class}: #{error.message}"
      )
    end

    Syrus::Metrics.counter(:syrus_chat_job_outcomes_recovered_total).increment(by: recovered) if recovered.positive?
    Rails.logger.info("[ChatScopedEventDeliveryReconcilerJob] recovered_job_outcomes=#{recovered}")
  end

  def recent_job_transitions
    StateTransition
      .where(subject_type: Job.polymorphic_name, created_at: RECOVERY_WINDOW.ago..)
      .includes(subject: :repository)
      .order(:id)
  end

  def recent_landed_trains
    MergeTrain
      .where(state: "succeeded", finished_at: RECOVERY_WINDOW.ago..)
      .where.not(integration_sha: [ nil, "" ])
      .includes(:epic, :repository, members: :job)
      .order(:id)
  end
end
