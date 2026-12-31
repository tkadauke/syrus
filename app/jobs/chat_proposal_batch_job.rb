class ChatProposalBatchJob < ApplicationJob
  queue_as :control_plane
  retry_on ChatProposalBatch::DispatchFailed, wait: 15.seconds, attempts: :unlimited
  retry_on ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout, wait: :polynomially_longer

  def perform(id, locale:)
    batch = ChatProposalBatch.find_by(id: id)
    return if !batch || batch.completed_at

    I18n.with_locale(locale) do
      Current.set(api_user: batch.user) { batch.process! }
    end
  end
end
