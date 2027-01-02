module Coworkers
  module MentionActivityProxy
    def proxied_agent_activity_chat
      links = Coworkers::Chat.where(source_chat_session_id: id, role: "mention")
        .includes(:chat_session).order(updated_at: :desc).to_a
      sessions = links.map(&:chat_session)
      busy_session_ids = live_mention_session_ids(sessions)
      link = links.find do |candidate|
        candidate.chat_session.turn_in_flight? || busy_session_ids.include?(candidate.chat_session_id)
      end
      link&.chat_session
    end

    private

    def live_mention_session_ids(sessions)
      return [] if sessions.empty?

      session_ids = sessions.map(&:id)
      session_ids_by_workdir = sessions.index_by { |session| session.workspace_root.to_s }
      live_agents = Syrus::Host::ActivityRecords.spawned_processes.live_agent
      processes = live_agents.where(chat_session_id: session_ids)
        .or(live_agents.where(workdir: session_ids_by_workdir.keys))
        .pluck(:chat_session_id, :workdir)

      processes.flat_map do |chat_session_id, workdir|
        [
          session_ids.include?(chat_session_id) ? chat_session_id : nil,
          session_ids_by_workdir[workdir]&.id
        ]
      end.compact.uniq
    end
  end

  module ChatExtension
    def self.install_into(scope)
      scope.effect("chat coworker resolver") do
        Syrus::Host::ChatSessions.extend_model do
          prepend(Coworkers::MentionActivityProxy) unless self < Coworkers::MentionActivityProxy
          unless reflect_on_association(:coworker_chat)
            has_one :coworker_chat,
              class_name: "Coworkers::Chat",
              foreign_key: :chat_session_id,
              inverse_of: :chat_session
          end

          define_method(:parent_archived?) do
            link = coworker_chat
            link && (link.coworker.nil? || link.coworker.state == "archived")
          end

          define_method(:managed_chat_archive?) do
            coworker_chat&.main? || parent_archived?
          end

          # Take the same parent lock as BranchLifecycle before touching a
          # session or participant. A preloaded parent may already be stale.
          define_method(:with_parent_archive_lock) do |visibility_only:, &mutation|
            link = coworker_chat
            unless link
              mutation.call
              next true
            end

            Coworkers::Coworker.transaction do
              parent = Coworkers::Coworker.lock.find_by(id: link.coworker_id)
              next false unless parent && parent.state != "archived"
              next false if link.main? && !visibility_only

              mutation.call
              true
            end
          end

          define_method(:coworker) do
            coworker_chat&.coworker || ::Coworker::Syrus.for(user)
          end

          define_method(:ephemeral_agent_turn?) { coworker_chat.present? }

          define_method(:owner_facing_chat_session) do
            link = Coworkers::Chat.find_by(chat_session_id: id)
            link&.mention? ? link.source_chat_session : self
          end

          define_method(:workspace_file_read_policy) do |relative_path|
            next unless coworker_chat

            Coworkers::WorkspaceFileReadPolicy.for(relative_path)
          end

          define_method(:coworker_workspace?) do
            coworker_chat.present?
          end

          define_method(:coworker_workspace_repository_id) do
            coworker_workspace_repository&.id
          end

          define_method(:coworker_workspace_repository) do
            linked_coworker = coworker_chat&.coworker
            next unless linked_coworker

            if association(:repository_attachments).loaded?
              attached = repository_attachments.filter_map(&:attachable)
              matched = attached.find { |repository| repository.remote_url == linked_coworker.workspace_repo }
              next matched if matched
            end

            linked_coworker.workspace_repository
          end
        end
        Syrus::Host::ChatMessages.install_after_commit_on_create(Coworkers::MentionMessageCallback, :delegate_coworker_mention)

        -> do
          Syrus::Host::ChatMessages.remove_after_commit_on_create(:delegate_coworker_mention)
          %i[with_parent_archive_lock parent_archived? managed_chat_archive? coworker ephemeral_agent_turn? owner_facing_chat_session workspace_file_read_policy coworker_workspace? coworker_workspace_repository coworker_workspace_repository_id].each do |method|
            Syrus::Host::ChatSessions.extend_model { remove_method(method) if instance_methods(false).include?(method) }
          end
        end
      end
    end
  end
end
