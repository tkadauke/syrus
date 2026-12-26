class RuntimeRelayCallPruneJob < ApplicationJob
  include SkipIfPending

  BATCH_SIZE = 1_000

  queue_as :cleanup

  def perform(batch_size: BATCH_SIZE, before: RuntimeRelayCall::RETENTION.ago)
    RuntimeRelayCall.prunable(before:).in_batches(of: batch_size) do |batch|
      channels = batch.where.not(session_ref: nil).distinct.pluck(:worker_key, :session_ref)
      batch.delete_all
      channels.each { |worker_key, session_ref| clear_unowned_channel(worker_key, session_ref) }
    end
  end

  private

  def clear_unowned_channel(worker_key, session_ref)
    return if RuntimeRelayCall.where(worker_key:, session_ref:).exists?
    return if active_runtime_session?(worker_key, session_ref)

    RuntimeRelay::ByteChannel.clear(worker_key, session_ref)
  end

  def active_runtime_session?(worker_key, session_ref)
    return false unless session_ref.match?(/\A\d+\z/)

    RuntimeSession.active.where(id: session_ref).any? { |session| session.relay_worker_key == worker_key }
  end
end
