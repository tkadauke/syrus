module Coworkers
  class BackgroundRunDestination
    ARTIFACT = "coworker_origin_chat_session_id"
    ROLES = %w[main side].freeze

    class Invalid < StandardError; end

    def self.for_launch!(chat_session)
      link = Coworkers::Chat.includes(:coworker, :chat_session).find_by(chat_session_id: chat_session.id)
      validate!(link, expected_chat: chat_session)
    end

    def self.for_workflow!(workflow)
      chat_id = workflow.artifact(ARTIFACT)
      return scheduled_main_chat!(workflow) if chat_id.blank?

      link = Coworkers::Chat.includes(:coworker, :chat_session).find_by(chat_session_id: chat_id)
      validate!(link, workflow: workflow)
    rescue Invalid => error
      workflow.set_artifact!("coworker_delivery_error", error.message)
      raise
    end

    def self.one_off?(workflow) = workflow.artifact(ARTIFACT).present?

    class << self
      private

      def validate!(link, expected_chat: nil, workflow: nil)
        raise Invalid, "the destination is not a coworker main or side chat" unless link && ROLES.include?(link.role)

        chat = link.chat_session
        coworker = link.coworker
        raise Invalid, "the destination chat no longer exists" if chat.deleted?
        raise Invalid, "the destination chat is archived" if chat.chat_participants.find_by(user_id: chat.user_id)&.hidden_at.present?
        raise Invalid, "the destination coworker is not active" unless coworker.state == "active"
        raise Invalid, "the destination owner does not match the coworker" unless chat.user_id == coworker.owner_user_id
        raise Invalid, "the destination chat changed while launching" if expected_chat && chat.id != expected_chat.id

        if workflow
          job = workflow.job
          raise Invalid, "the recorded destination belongs to another coworker" unless job.origin == "coworkers" && job.origin_id.to_s == coworker.id.to_s
          raise Invalid, "the recorded destination belongs to another owner" unless job.user_id == chat.user_id
        end
        chat
      end

      def scheduled_main_chat!(workflow)
        job = workflow.job
        coworker = Coworkers::Coworker.find(job.origin_id)
        coworker.coworker_chats.find_by!(role: "main").chat_session
      end
    end
  end
end
