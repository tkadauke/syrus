require "forwardable"

module Syrus
  module Host
    # Chat session lookups and creation, the first-turn enqueue, and the one
    # hook plugins use to extend the chat session model. Turns, broadcasts,
    # and other associations are not promised.
    module ChatSessions
      extend SingleForwardable

      def_delegators "::ChatSession", :where, :active, :find, :find_by, :create!, :fallback_title_for

      # Shares and administrative visibility do not confer membership.
      def self.groups_for(user)
        ::ChatSession.active.ordinary_chats.where(conversation_kind: "group", origin_platform: nil,
          id: ::ChatParticipant.where(user_id: user.id).select(:chat_session_id))
      end

      def self.create_group!(owner:, member:)
        ::ChatSession.transaction do
          group = ::ChatSession.create!(user: owner, conversation_kind: "group")
          group.chat_participants.create!(user: member, role: "member")
          group
        end
      end

      def self.restore_from_archive!(chat) = chat.restore_from_archive!

      def self.effort_levels = ::ChatSession::EFFORT_LEVELS

      def self.enqueue_turn(chat, message) = ::ChatSessions::Creator.enqueue_turn(chat, message)

      # Evaluates the block against the chat session class (prepend, has_one,
      # define_method). The caller owns removing what it added.
      def self.extend_model(&block) = ::ChatSession.class_eval(&block)
    end
  end
end
