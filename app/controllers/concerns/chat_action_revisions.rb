# Keep the picker revision check and the existing owner write in one transaction.
module ChatActionRevisions
  extend ActiveSupport::Concern

  included do
    around_action :check_queued_revision, only: %i[update_queued_message destroy_queued_message], if: -> { params.key?(:action_revision) }
    around_action :check_note_revision, only: %i[update_scratchpad_item destroy_scratchpad_item], if: -> { params.key?(:action_revision) }
    around_action :check_note_order, only: :reorder_scratchpad_items, if: -> { params.key?(:previous_order) }
  end

  private

  def check_queued_revision
    ApplicationRecord.transaction do
      row = find_chat_session.queued_messages.lock.find_by(id: params[:queued_message_id])
      if row&.visible_queued_draft? && row.updated_at.utc.iso8601(6) == params[:action_revision]
        yield
      else
        stale_chat_action
      end
    end
  end

  def check_note_revision
    ApplicationRecord.transaction do
      row = find_chat_session.scratchpad_items.lock.find_by(id: params[:item_id])
      if row && row.updated_at.utc.iso8601(6) == params[:action_revision]
        yield
      else
        stale_chat_action
      end
    end
  end

  def check_note_order
    ApplicationRecord.transaction do
      ids = find_chat_session.scratchpad_items.lock.pluck(:id)
      if ids == params[:previous_order] && ids.sort == Array(params[:ids]).map(&:to_i).sort
        yield
      else
        stale_chat_action
      end
    end
  end

  def stale_chat_action
    render_error("stale_action", t("api.chats.errors.stale_action"), status: :conflict)
  end
end
