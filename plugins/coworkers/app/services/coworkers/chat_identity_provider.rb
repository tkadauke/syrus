module Coworkers
  class ChatIdentityProvider
    include Syrus::Host::ChatIdentityProvider

    class << self
      def chat_identities(chat_session:, user:)
        identities = Coworkers::Chat.where(chat_session_id: chat_session.id)
          .includes(coworker: { avatar_attachment: :blob }).filter_map do |link|
          next archived_identity(link) if link.archived_identity?
          next unless link.coworker.owner_user_id == user.id

          identity(link.coworker, role: link.role)
        end
        roster = Coworkers::ChatAgent.where(chat_session_id: chat_session.id)
          .includes(coworker: { avatar_attachment: :blob }).filter_map do |entry|
          next unless entry.coworker.owner_user_id == user.id

          identity(entry.coworker, role: "roster")
        end
        identities + roster
      end

      def chat_turn_identity(chat_session:, message:)
        coworker = linked_coworker(chat_session)
        identity(coworker) if coworker
      end

      # Coworker-owned turns preserve the host invariant exactly: a direct
      # chat speaks automatically, while a multi-human chat requires an
      # explicit mention of an addressable agent. Returning nil for all other
      # chats leaves the generic host policy in charge.
      def chat_turn_trigger(chat_session:, message:, mentions:)
        owns_turn = linked_coworker(chat_session)
        return unless owns_turn

        trigger = chat_session.chat_participants.count <= 1 || Array(mentions).any? do |mention|
          mentionable = Syrus::Host::MentionablesResolver.find(kind: mention["kind"], id: mention["id"])
          mentionable&.agentic? && mentionable.addressable_in?(chat_session)
        end
        { trigger: trigger, reason: trigger ? "addressed coworker turn" : "unaddressed group turn" }
      end

      def chat_search_ownership(user:)
        { key: "coworkers", filter_field: "coworker_id" }
      end

      def chat_group_ownership(user:)
        links = Coworkers::Chat.includes(coworker: { avatar_attachment: :blob })
          .where(coworker_id: Coworkers::Coworker.where(owner_user_id: user.id)).or(
            Coworkers::Chat.where(coworker_id: nil, chat_session_id: Syrus::Host::ChatSessions.where(user_id: user.id))
          )
        metadata = links.index_with do |link|
          { agent_appearance: appearance_for(link).merge(
            coworker_id: link.coworker_id, coworker_chat_role: link.role,
            side_chat_action_path: link.coworker_id ? "/api/v1/app/coworkers/#{link.coworker_id}/chats" : nil,
            archived: link.archived_identity?
          ).compact }
        end.transform_keys(&:chat_session_id)
        named_scopes = links.reject(&:mention?).group_by { |link| link.coworker&.name || link.archived_coworker_name }.map do |name, coworker_links|
          { name:, chat_session_ids: coworker_links.map(&:chat_session_id) }
        end
        {
          key: "coworkers",
          label: I18n.t("api.coworkers.chat_group"),
          chat_session_ids: metadata.keys,
          metadata_by_chat_session_id: metadata,
          named_scopes:
        }
      end

      def chat_message_presentations(messages:)
        Coworkers::PayloadContributor.message_presentations(messages: messages)
      end

      def chat_status_contributions(chat_sessions:, user:)
        links = Coworkers::Chat.where(chat_session_id: chat_sessions.map(&:id))
          .includes(coworker: { avatar_attachment: :blob })
        links.to_h do |link|
          coworker = link.coworker
          if coworker.nil?
            archived = archived_identity(link)
            next [ link.chat_session_id, { identity: archived, badges: [ { kind: "coworker", name: link.archived_coworker_name, archived: true } ] } ]
          end
          [ link.chat_session_id, {
            identity: identity(coworker, role: link.role),
            badges: [ { kind: "coworker", id: coworker.id, name: coworker.name } ]
          } ]
        end
      end

      private

      def linked_coworker(chat_session)
        Coworkers::Chat.includes(:coworker).find_by(chat_session_id: chat_session.id)&.coworker
      end

      def identity(coworker, role: nil)
        {
          provider: "coworkers", kind: "coworker", id: coworker.id,
          role: role,
          snapshot: appearance(coworker).merge(label: coworker.name)
        }.compact
      end

      def archived_identity(link)
        {
          provider: "coworkers", kind: "coworker", role: link.role, archived: true,
          snapshot: appearance_for(link).merge(label: link.archived_coworker_name)
        }
      end

      def appearance_for(link)
        return appearance(link.coworker) if link.coworker

        { name: link.archived_coworker_name, handle: link.archived_coworker_handle,
          accent_hex: link.archived_coworker_accent_hex, avatar_key: link.archived_coworker_avatar_key,
          avatar_url: nil }
      end

      def appearance(coworker)
        {
          name: coworker.name, handle: coworker.handle,
          accent_hex: coworker.accent_hex, avatar_key: coworker.avatar_key,
          avatar_url: coworker.avatar_url
        }
      end
    end
  end
end
