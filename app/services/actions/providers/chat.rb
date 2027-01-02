module Actions
  module Providers
    class Chat
      KEY = "chat"
      EXPLICIT = %w[rename branch copy_link hide unhide mark_read mark_unread pin unpin].freeze

      def self.discover(context)
        rows = { "new_chat" => true, "new_in_repository" => repositories(context.user).exists? }
        target = context.current
        if target&.dig(:type) == "chat"
          chat = context.user.accessible_chat_sessions.active.find_by(id: target[:id])
          return rows unless chat && chat.id.to_s == target[:id] && revision(chat) == target[:revision]

          rows.merge(new(context.user, chat).availability)
        else
          EXPLICIT.each { |key| rows[key] = true if candidates(context.user, key).exists? }
          rows
        end
      end

      def self.revision(chat)
        revision_for(chat, chat.active_loop, coding_jobs_by_chat([ chat ]))
      end

      def self.coding_jobs_by_chat(chats)
        ids = chats.select(&:coding?).map(&:id)
        return {} if ids.empty?

        Job.where(linked_chat_id: ids, state: "coding").order(:id).pluck(:linked_chat_id, :id, :branch_name)
          .each_with_object({}) do |(chat_id, id, branch), jobs|
            (jobs[chat_id] ||= []) << [ id, branch ]
          end
      end

      def self.revision_for(chat, loop_record, jobs)
        coding_jobs = jobs.fetch(chat.id, []) if chat.coding?
        state = [ chat.id, chat.repository_id, chat.last_message_at&.iso8601(6), chat.current_turn_message_id,
          loop_record&.id, loop_record&.status, loop_record&.updated_at&.iso8601(6),
          chat.active_goal&.id, chat.active_goal&.updated_at&.iso8601(6), coding_jobs, chat.coding_checkout_branch ]
        "#{chat.entity_revision}|#{Digest::SHA256.hexdigest(state.to_json)}"
      end

      private_class_method :revision_for, :coding_jobs_by_chat

      # Delivery records for cross-chat messages and scoped events belong to
      # those workflows. Only ordinary one-shot reminders can be cancelled.
      def self.reminders(chat)
        chat.wakeups.pending.where(user_id: chat.user_id).order(:fire_at, :id).select { |wakeup| wakeup.metadata.blank? }
      end

      def self.repositories(user)
        Repository.accessible_to(user).active
      end

      def self.search_repositories(scope, query)
        owner, name = query.split("/", 2)
        pattern = "%#{ActiveRecord::Base.sanitize_sql_like(owner.to_s)}%"
        if name
          scope.where("owner LIKE ? AND name LIKE ?", pattern, "%#{ActiveRecord::Base.sanitize_sql_like(name)}%")
        else
          scope.where("owner LIKE ? OR name LIKE ?", pattern, pattern)
        end
      end

      def self.candidates(user, key)
        chats = user.accessible_chat_sessions.active.where.not(chat_participants: { id: nil })
        chats = key == "unhide" ? chats.where.not(chat_participants: { hidden_at: nil }) : chats.where(chat_participants: { hidden_at: nil })
        chats = chats.where(user_id: user.id, pinned: key == "unpin") if %w[pin unpin].include?(key)
        if %w[mark_read mark_unread].include?(key)
          read_at = "COALESCE(chat_participants.last_read_at, chat_sessions.last_read_at)"
          chats = chats.where.not(last_message_at: nil)
          chats = if key == "mark_read"
            chats.where("#{read_at} IS NULL OR #{read_at} < chat_sessions.last_message_at")
          else
            chats.where("#{read_at} >= chat_sessions.last_message_at")
          end
        end
        chats
      end

      def self.lookup(key, query, context)
        pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query)}%"
        if key == "new_in_repository"
          return search_repositories(repositories(context.user), query).order(:owner, :name).limit(context.limit).map do |repo|
            { type: "repository", id: repo.id.to_s, revision: repo.updated_at.iso8601(6), label: repo.slug }
          end
        end
        return [] unless EXPLICIT.include?(key) && context.current&.dig(:type) != "chat"

        scope = candidates(context.user, key).where("chat_sessions.title LIKE ? OR chat_sessions.id = ?", pattern, query.to_i)
        scope = scope.preload(coworker_chat: :coworker) if ChatSession.reflect_on_association(:coworker_chat)
        chats = scope.preload(:active_goal, repository_attachments: :attachable).reorder(id: :desc).limit(context.limit).to_a
        return [] if chats.empty? || context.cancelled?

        if key == "branch"
          allowed = repositories(context.user).where(id: chats.filter_map(&:repository_id)).pluck(:id).to_set
          chats.select! { |chat| !chat.repository_id || allowed.include?(chat.repository_id) }
        end
        loops = ChatLoop.non_terminal.where(chat_session_id: chats.map(&:id)).order(:id).index_by(&:chat_session_id)
        jobs = coding_jobs_by_chat(chats)
        chats.map do |chat|
          break [] if context.cancelled?

          { type: "chat", id: chat.id.to_s, revision: revision_for(chat, loops[chat.id], jobs), label: "CHAT-#{chat.id} #{chat.title}".truncate(256) }
        end
      end

      def initialize(user, chat)
        @user = user
        @chat = chat
      end

      def availability
        member = @chat.chat_participants.find_by(user: @user)
        rows = %w[copy_link find bookmarks pins].index_with(true)
        return rows unless member

        has_messages = @chat.active_messages.exists?
        if !@chat.repository || self.class.repositories(@user).exists?(@chat.repository.id)
          rows["branch"] = true
          rows["fork"] = true if has_messages
        end
        rows["rename"] = true
        rows[member.hidden_at ? "unhide" : "hide"] = true
        read_at = member.last_read_at || @chat.last_read_at
        if @chat.last_message_at
          rows[read_at && read_at >= @chat.last_message_at ? "mark_unread" : "mark_read"] = true
        end
        if @chat.group?
          rows["participants"] = true
          rows["remove"] = true if member.role != "owner" || @chat.chat_participants.where.not(role: "owner").exists?
        end
        return rows unless @chat.user_id == @user.id

        busy = @chat.agent_busy? || @chat.turn_in_flight?
        idle = busy ? I18n.t("api.chats.actions.busy") : true
        rows[@chat.pinned? ? "unpin" : "pin"] = true unless member.hidden_at
        rows["share"] = true
        rows["revoke"] = true if @chat.chat_shares.exists?
        rows["destroy"] = true if @chat.independently_archivable?
        rows["clear_messages"] = idle if has_messages
        rows["stop"] = true if busy && !@chat.stop_requested_at
        rows["retry_turn"] = true if App::ChatTurnRetryState.for(@chat)&.dig(:retryable)
        rows["switch_provider"] = idle if User.chat_providers.any? { |name| name != @chat.effective_chat_provider && @user.chat_provider_configured?(name) }
        rows["edit_goal"] = rows["stop_goal"] = idle if @chat.active_goal&.status.in?(%w[active paused])
        # Browser repository changes follow the same first-message boundary
        # as the Chat settings endpoint, including after clearing history.
        if !has_messages && !@chat.messages.exists? && !@chat.coding_checkout_branch && !@chat.mode.in?(%w[coding local]) && @chat.independently_archivable?
          rows["attach"] = idle if self.class.repositories(@user).where.not(id: @chat.attached_repositories.select(:id)).exists?
          rows["detach"] = idle if @chat.attached_repositories.exists?
        end
        repo = @chat.repository
        if repo && !repo.archived_at && RepositoryPolicy.new(@user, repo).write?
          rows["proposal"] = idle if has_messages
          coding(rows, idle, repo) if Feature.coding_mode_enabled? && @chat.coding? && @chat.coding_checkout_branch.present?
        end
        automation(rows, idle, has_messages) unless @chat.mcp_bridge? || @chat.group?
        rows
      end

      private

      def automation(rows, idle, has_messages)
        rows["summarize"] = idle if has_messages
        rows["schedule"] = true
        rows["cancel_wakeup"] = true if self.class.reminders(@chat).any?
        loop_record = @chat.active_loop
        if loop_record
          rows["pause_loop"] = true if loop_record.active?
          rows["resume_loop"] = true if loop_record.paused? && !loop_record.expired?
          rows["stop_loop"] = true
        else
          rows["start_loop"] = true
        end
      end

      def coding(rows, idle, repo)
        jobs = Job.where(linked_chat_id: @chat.id, state: "coding")
        return if jobs.exists? && (!jobs.one? || !jobs.exists?(repository: repo, branch_name: @chat.coding_checkout_branch))

        rows["cancel_coding_checkout"] = idle
        if jobs.exists?
          rows["create_coding_handoff"] = @chat.coding_checkout_uncommitted? ? I18n.t("api.chats.errors.coding_checkout_dirty") : idle
        elsif !repo.jobs.exists?(branch_name: @chat.coding_checkout_branch) && !@chat.coding_checkout_branch.match?(%r{\Asyrus/(direct|job)-\d+\z})
          return if @chat.pending_actions.where(action: "submit_coding_changes", state: %w[queued pending confirming]).exists?

          rows["submit"] = @chat.coding_checkout_uncommitted? ? I18n.t("api.chats.errors.coding_checkout_dirty") : idle
        end
      end
    end
  end
end
