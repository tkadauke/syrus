require "net/http"
require "uri"
require "base64"

module Api
  module V1
    module App
      class ChatsController < BaseController
        include ChatIndexPayload
        include ChatMessagePagination
        include ChatPendingActions
        include ChatProposalMutation
        include ChatProposalOutcome
        include ChatProviderOptions
        include ChatSearch
        include ChatTurnStreaming
        include ChatSerialization
        include ChatGoalActions
        include ChatMessageParams
        include ChatSessionLifecycle
        include ChatLockErrors
        include ChatProposalOutcomeNotice
        include ChatIngressIdempotency

        HIDDEN_CHATS_PAGE_SIZE = 20
        MEDIA_PAGE_SIZE = 24
        CODING_RELAY_RETRY_AFTER_SECONDS = 30
        CODING_RELAY_READ_TIMEOUT_SECONDS = 10
        CODING_TREE_MAX_BYTES = 16.megabytes
        CODING_DIFF_MAX_BYTES = 64.megabytes
        CODING_FILE_MAX_BYTES = 500.kilobytes
        PRODUCT_OWNER_EPIC_JOB_MESSAGE = "Product owners cannot add Jobs to Epics directly — " \
          "claim the Epic as a developer to elaborate it.".freeze

        def index
          return unless validate_chat_index_settings

          payload = PerformanceLogging.phase("chats_index_payload") {
            groups_payload = PerformanceLogging.phase("chats_index.groups") { recent_chats_index_json }
            {
              groups: groups_payload.fetch(:groups),
              groups_has_more: groups_payload.fetch(:has_more),
              groups_next_offset: groups_payload.fetch(:next_offset),
              available_chat_types: chat_index_available_chat_types,
              available_agents: chat_index_available_agents,
              agent_appearances: groups_payload.fetch(:agent_appearances),
              provider_availability: groups_payload.fetch(:provider_availability)
            }
          }
          expires_in 30.seconds, public: false
          return unless stale?(etag: payload, public: false)

          render json: payload
        end

        def more
          before_id = Integer(params[:before_id], exception: false)
          if before_id.blank? || before_id <= 0
            render_error("validation_failed", t("api.chats.errors.before_id_required"), status: :unprocessable_content)
            return
          end

          return unless validate_chat_index_settings

          group_by = chat_index_settings.fetch(:group_by)
          group_key = params[:group_key].to_s.presence
          if group_key.blank? && group_by == "repository" && params[:repository_id].present?
            group_key = params[:repository_id].to_s == "general" ? "general" : params[:repository_id].to_s
          end
          if group_key.blank?
            render_error("validation_failed", t("api.chats.errors.group_key_required"), status: :unprocessable_content)
            return
          end
          if group_by == "shared" && group_key != "shared-with-me"
            render_error("validation_failed", t("api.chats.errors.group_key_required"), status: :unprocessable_content)
            return
          end

          scope = chat_index_group_scope(group_by: group_by, group_key: group_key)
          cursor = scope.find_by(id: before_id)
          unless cursor
            render_error("not_found", t("api.chats.errors.cursor_not_found"), status: :not_found)
            return
          end

          payload = PerformanceLogging.phase("chats_more_payload", before_id: before_id, group_by: group_by, group_key: group_key) {
            chats, has_more = paginated_chat_index_group(scope, before_chat: cursor)
            context = PerformanceLogging.phase("chats_more.context", count: chats.size) { chat_index_context_for(chats) }
            {
              chats: PerformanceLogging.phase("chats_more.serialize", count: chats.size) { chats.map { |chat_session| chat_nav_json(chat_session, context: context) } },
              has_more: has_more,
              agent_appearances: chat_nav_agent_appearances(chats),
              provider_availability: chat_nav_provider_availability(chats)
            }
          }
          expires_in 30.seconds, public: false
          return unless stale?(etag: payload, public: false)

          render json: payload
        end

        def show
          chat_session = find_chat_session
          payload = chat_payload(chat_session)
          return unless stale?(etag: chat_payload_etag(chat_session, payload))

          render json: payload
        end

        def mentionables
          chat = find_chat_session
          query = params[:q].to_s.first(100)
          suggestions = Rails.cache.fetch([ "chat-mentionables", chat.cache_key_with_version, Current.user.cache_key_with_version, Digest::SHA256.hexdigest(query) ], expires_in: 15.seconds) do
            Mentionables::Suggestions.for(chat: chat, user: Current.user, query: query)
          end
          render json: { mentionables: suggestions }
        end

        # Lightweight payload for the CHAT-<id> hover preview card — unlike
        # #show, this does not load the transcript/messages/bookmarks/
        # scratchpad via chat_payload, which is far too heavy for a hover
        # card fetch.
        def preview
          chat_session = find_chat_session
          payload = PerformanceLogging.phase("chat_preview_payload", chat_id: chat_session.id) { chat_preview_json(chat_session) }
          expires_in 30.seconds, public: false
          return unless stale?(etag: payload, public: false)

          render json: payload
        end

        def update
          chat_session = ChatSession.find(params[:id])
          unless chat_session.user_id == Current.user.id
            render_error("forbidden", t("api.chats.errors.update_forbidden"), status: :forbidden)
            return
          end

          chat_params = params[:chat]
          if chat_params.respond_to?(:key?) && chat_params.key?(:chat_provider)
            render_error("validation_failed", t("api.chats.errors.provider_switch_endpoint_required"), status: :unprocessable_content)
            return
          end

          if chat_params.respond_to?(:key?) && chat_params.key?(:repository_id)
            update_chat_repository(chat_session, chat_params[:repository_id])
            return
          end

          if chat_params.respond_to?(:key?) && chat_params.key?(:chat_model)
            model = chat_params[:chat_model].to_s.strip.presence
            if model
              valid_models = available_chat_models_for(chat_session).map { |m| m[:value] }
              unless valid_models.include?(model)
                render_error("validation_failed", t("api.chats.errors.invalid_model"), status: :unprocessable_content)
                return
              end
            end

            chat_session.update!(chat_model: model)
            render json: chat_metadata_payload(chat_session, message: "Chat model updated.")
            return
          end

          if chat_params.respond_to?(:key?) && chat_params.key?(:mode)
            mode = chat_params[:mode].to_s.strip.presence
            if mode && !ChatSession::MODES.include?(mode)
              render_error("validation_failed", t("api.chats.errors.invalid_mode", modes: ChatSession::MODES.join(", ")), status: :unprocessable_content)
              return
            end
            if mode == "coding" && !Feature.coding_mode_enabled?
              render_error("feature_disabled", t("api.chats.errors.coding_mode_disabled"), status: :unprocessable_content)
              return
            end
            if mode == "local" && !Feature.local_mode_enabled?
              render_error("validation_failed", t("api.chats.errors.local_mode_disabled"), status: :unprocessable_content)
              return
            end

            chat_session.update!(mode: mode)
            render json: chat_metadata_payload(chat_session, message: "Chat mode updated.")
            return
          end

          if chat_params.respond_to?(:key?) && chat_params.key?(:chat_effort)
            effort = chat_params[:chat_effort].to_s.strip.presence
            if effort && !ChatSession::EFFORT_LEVELS.include?(effort)
              render_error("validation_failed", t("api.chats.errors.invalid_effort", levels: ChatSession::EFFORT_LEVELS.join(", ")), status: :unprocessable_content)
              return
            end

            chat_session.update!(chat_effort: effort)
            render json: chat_metadata_payload(chat_session, message: "Chat effort updated.")
            return
          end

          pinned = if chat_params.respond_to?(:key?) && chat_params.key?(:pinned)
            params[:chat][:pinned]
          else
            params[:pinned]
          end
          if pinned.nil?
            render_error("validation_failed", t("api.chats.errors.pinned_required"), status: :unprocessable_content)
            return
          end

          pinned = ActiveModel::Type::Boolean.new.cast(pinned)
          chat_session.update!(pinned: pinned)

          render json: chat_metadata_payload(chat_session, message: chat_session.pinned? ? "Chat pinned" : "Chat unpinned")
        end

        def share
          chat_session = find_chat_session
          chat_session.with_lock do
            chat_session.update!(share_token: SecureRandom.uuid) if chat_session.share_token.blank?
          end

          render json: { share_url: shared_chat_url(token: chat_session.share_token) }
        end

        def search
          query = search_query
          scope = filtered_chat_search_scope
          return if performed?

          page = search_page

          if query.present?
            render json: search_payload_for_query(scope, query, page)
          else
            render json: search_payload_for_scope(scope, page)
          end
        end

        def search_messages
          query = search_query
          if query.blank?
            render_error("validation_failed", t("api.chats.errors.query_required"), status: :unprocessable_content)
            return
          end

          chat_session = visible_chat_scope.find(params[:chat_session_id])
          matches = chat_search_rows(query, chat_session_id: chat_session.id, limit: SEARCH_MESSAGE_PAGE_SIZE + 1)
          render json: {
            matches: matches.first(SEARCH_MESSAGE_PAGE_SIZE).map { |row| chat_search_match_json(row) },
            has_more: matches.size > SEARCH_MESSAGE_PAGE_SIZE
          }
        end

        def hidden
          page = [ Integer(params[:page], exception: false).to_i, 1 ].max
          scope = hidden_chat_scope
          total = scope.count
          chats = scope.preload(repository_attachments: :attachable)
            .order("chat_participants.hidden_at DESC", id: :desc)
            .offset((page - 1) * HIDDEN_CHATS_PAGE_SIZE)
            .limit(HIDDEN_CHATS_PAGE_SIZE)
          context = chat_index_context_for(chats)

          render json: {
            chats: chats.map { |chat_session| hidden_chat_json(chat_session, context: context) },
            agent_appearances: chat_nav_agent_appearances(chats),
            total: total,
            page: page,
            per_page: HIDDEN_CHATS_PAGE_SIZE,
            total_pages: (total.to_f / HIDDEN_CHATS_PAGE_SIZE).ceil
          }
        end

        def messages
          chat_session = find_chat_session
          before_id = Integer(params[:before], exception: false)
          # No default message count: the window is sized by the rows it will
          # render, and a flat ceiling of thirty messages undoes that for the
          # case the window exists for -- a collapsed run of tool calls draws
          # one row, so thirty messages of it leave the reader a surface with
          # nothing to scroll. A client that asks for a count still gets it.
          limit = Integer(params[:limit], exception: false)
          messages, has_more_older = paginated_before(chat_session, before_id, limit: limit)
          payload = PerformanceLogging.phase("chat_messages_payload", chat_id: chat_session.id, before_id: before_id) {
            {
              has_more_older: has_more_older,
              messages: PerformanceLogging.phase("chat_messages.messages_json", chat_id: chat_session.id, message_count: messages.size) { messages_json(messages, repository: chat_session.repository) }
            }
          }
          return unless stale?(etag: chat_payload_etag(chat_session, payload))

          render json: payload
        end

        def full_message_content
          chat_session = find_chat_session
          message = chat_session.messages.active.find(params[:message_id])
          shell_command = if message.content.is_a?(Hash) && message.content["chat_shell_command_id"].present?
            chat_session.chat_shell_commands.find_by(id: message.content["chat_shell_command_id"])
          end
          render json: {
            content: ::App::ChatMessagePayload.full_content(message.content),
            chat_shell_command_output: shell_command&.output
          }
        end

        def chat_payload_etag(chat_session, payload)
          last_message = chat_session.messages.active.order(id: :desc).pick(:id, :updated_at)
          # Chat payloads combine the session revision with independently
          # updated records and live process/plugin state. Hash the assembled
          # representation so a 304 can never hide one of those transitions.
          [ chat_session.entity_revision, last_message, Current.user.id, Digest::SHA256.hexdigest(payload.to_json) ]
        end

        def new
          repository = default_chat_repository
          payload = {
            default_repository_id: repository&.id,
            repositories: chat_repository_scope.map { |repo| repository_json(repo) },
            effective_chat_provider: Current.user.effective_chat_provider,
            effective_chat_provider_label: chat_provider_label(Current.user.effective_chat_provider),
            chat_provider_options: chat_provider_options(nil)
          }
          expires_in 30.seconds, public: false
          return unless stale?(etag: payload, public: false)

          render json: payload
        end

        # Create the first-run onboarding chat: attached to the operator's
        # first active repository, flagged onboarding (so the agent gets the
        # onboarding script), and seeded with a kickoff message so the agent
        # welcomes the operator immediately.
        def onboarding
          # Idempotent: the onboarding step (and its "open chat" follow-ups)
          # should always land on the one onboarding chat, not spawn new ones.
          existing = Current.user.onboarding_chat
          if existing
            render json: chat_created_payload(existing, message: "Chat opened."), status: :ok
            return
          end

          repository = Current.user.repositories.active.order(:owner, :name).first
          chat_session = nil
          user_message = nil

          ApplicationRecord.transaction do
            chat_session = ChatSession.create!(
              user: Current.user,
              repository: repository,
              onboarding: true,
              last_message_at: Time.current
            )
            user_message = chat_session.messages.create!(
              role: "user",
              content: { "text" => "I just finished setting up Syrus. Show me how it works and help me get started." },
              sender_user_id: Current.user.id
            )
            chat_session.pin_chat_provider!
          end

          enqueue_chat_title(chat_session, user_message)
          enqueue_chat_turn(chat_session, user_message)

          render json: chat_created_payload(chat_session, message: "Chat created."), status: :created
        rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked, ActiveRecord::StatementTimeout, SolidQueue::Job::EnqueueError => e
          raise unless transient_chat_lock_error?(e)

          render_temporary_chat_lock_error
        end

        def create
          chat_session = create_chat_session
          return if performed?

          ActiveRecord.after_all_transactions_commit { Metrics::ProductUsage.record(:chat_created) }
          render json: chat_created_payload(chat_session, message: chat_session.messages.exists? ? "Message sent." : "Chat created."), status: :created
        rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked, ActiveRecord::StatementTimeout, SolidQueue::Job::EnqueueError => e
          raise unless transient_chat_lock_error?(e)

          render_temporary_chat_lock_error
        end

        def message
          chat_session = find_chat_session
          text = message_text
          if text.blank? && !message_has_attachments?
            render_error("validation_failed", t("api.chats.errors.message_blank"), status: :unprocessable_content)
            return
          end
          if !message_has_attachments? && (command_result = ChatGoalCommand.new(chat_session: chat_session, user: Current.user).call(text)).handled
            enqueue_chat_title_for_goal(chat_session, command_result.goal)
            render json: chat_mutation_payload(chat_session, message: command_result.message, include: :active_goal)
            return
          end
          if !message_has_attachments? && (command_result = ChatLoopCommand.new(chat_session: chat_session, user: Current.user).call(text)).handled
            render json: chat_mutation_payload(chat_session, message: command_result.message)
            return
          end
          content = message_content(text)
          return if performed?

          chat_provider = nil
          if params[:chat_provider].present? && !chat_session.messages.exists?
            chat_provider = validated_chat_provider_param(params[:chat_provider])
            return if performed?
          end

          user_message = nil
          mentions = chat_session.resolve_mentions(text)
          turn_triggered = chat_session.should_trigger_agent?(mentions)
          ApplicationRecord.transaction do
            chat_session.update!(
              last_message_at: Time.current,
              chat_provider: chat_provider || chat_session.chat_provider
            )
            user_message = chat_session.messages.create!(role: "user", content: content, mentions: mentions, sender_user_id: Current.user.id, client_idempotency_key: params[:client_idempotency_key], skip_turn_trigger: !turn_triggered)
            chat_session.pin_chat_provider!
          end
          chat_session.reload
          if (chat_session.title.blank? || chat_session.title_auto_fallback?) && (title_message = first_user_message(chat_session))
            enqueue_chat_title(chat_session, title_message)
          end
          enqueue_chat_turn(chat_session, user_message) if turn_triggered
          ActiveRecord.after_all_transactions_commit { Metrics::ProductUsage.record(:chat_message_sent) }

          if stream_request?
            stream_chat_turn(chat_session, user_message, turn_enqueued: turn_triggered)
            return
          end

          render json: chat_mutation_payload(chat_session, message: "Message sent.")
        rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked, ActiveRecord::StatementTimeout, SolidQueue::Job::EnqueueError => e
          raise unless transient_chat_lock_error?(e)

          render_temporary_chat_lock_error
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence.presence || t("api.chats.errors.goal_invalid"), status: :unprocessable_content)
        rescue ActiveRecord::RecordNotFound => e
          render_error("not_found", e.message, status: :not_found)
        rescue ArgumentError => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        end

        def message_delivery
          chat_session = find_chat_session
          key = params[:client_idempotency_key].to_s
          delivered = key.present? && ChatIngressReceipt.exists?(
            sender_user: Current.user,
            chat_session: chat_session,
            idempotency_key: key,
            response_status: 200..299
          )

          render json: { delivered: delivered }
        end

        def stop
          chat_session = find_chat_session
          chat_session.update!(stop_requested_at: Time.current)
          request_chat_process_kill!(chat_session, kinds: [ "agent" ])
          ChatStopReconciler.reconcile!(chat_session: chat_session)
          chat_session.reload.broadcast_controls if chat_session.stop_requested_at?

          render json: chat_mutation_payload(chat_session, message: "Stop requested.")
        end

        def retry_turn
          chat_session = find_chat_session
          result = ChatTurnAutoRetryReconciler.perform_now!(chat_session)

          unless result.performed?
            render_error("retry_unavailable", result.message, status: retry_turn_error_status(result))
            return
          end

          render json: chat_mutation_payload(chat_session, message: result.message)
        rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked, ActiveRecord::StatementTimeout, SolidQueue::Job::EnqueueError => e
          raise unless transient_chat_lock_error?(e)

          render_temporary_chat_lock_error
        end

        def daemon_connection
          chat_session = find_chat_session

          unless Feature.local_mode_enabled?
            render_error("forbidden", t("api.chats.errors.local_mode_disabled"), status: :forbidden)
            return
          end

          unless chat_session.mode == "local"
            render_error("validation_failed", t("api.chats.errors.not_local_mode"), status: :unprocessable_content)
            return
          end

          state = params[:state].to_s.strip
          unless ChatSession::DAEMON_STATES.include?(state)
            render_error("validation_failed", t("api.chats.errors.invalid_daemon_state", states: ChatSession::DAEMON_STATES.join(", ")), status: :unprocessable_content)
            return
          end

          attrs = { local_daemon_state: state }
          if state == "connected"
            attrs[:local_daemon_repo] = params[:repo].to_s.strip.presence
            attrs[:local_daemon_branch] = params[:branch].to_s.strip.presence
          else
            attrs[:local_daemon_repo] = nil
            attrs[:local_daemon_branch] = nil
          end

          chat_session.update!(attrs)

          render json: { message: "Daemon connection state updated." }
        end

        def switch_provider
          chat_session = find_chat_session
          provider = validated_chat_provider_param(params[:provider], allow_blank: false)
          return if performed?

          if chat_session.turn_in_flight? || chat_session.agent_busy?
            render_error("turn_in_flight", t("api.chats.errors.provider_switch_turn_in_flight"), status: :unprocessable_content)
            return
          end

          SwitchChatProviderJob.perform_later(chat_session.id, provider)

          render json: { message: "Switching to #{provider}." }
        end

        def rename
          chat_session = find_chat_session
          name = chat_name
          if name.blank?
            render_error("validation_failed", t("api.chats.errors.name_blank"), status: :unprocessable_content)
            return
          end

          if name.length > ChatSession::TITLE_MAX_LENGTH
            render_error("validation_failed", t("api.chats.errors.name_too_long", max: ChatSession::TITLE_MAX_LENGTH), status: :unprocessable_content)
            return
          end
          chat_session.rename!(name)

          render json: chat_metadata_payload(chat_session.reload, message: "Chat renamed.")
        end

        def branch
          source_chat = find_branch_source_chat_session
          return if performed?

          branched_chat = nil
          ApplicationRecord.transaction do
            branched_chat = ChatSession.create!(
              user: Current.user,
              repository: source_chat.repository,
              title: branch_chat_title(source_chat),
              chat_provider: source_chat.chat_provider,
              last_message_at: Time.current
            )
            branch_chat_messages!(source_chat, branched_chat)
            branched_chat.pin_chat_provider! if branched_chat.messages.exists?
          end

          render json: { id: branched_chat.id, app_path: chat_path(branched_chat) }, status: :created
        end

        # Soft-deletes a chat: the ChatSession row gets deleted_at/
        # deleted_by_user_id set instead of being destroyed. Dependent
        # rows (messages, bookmarks, queued messages, attachments,
        # proposals, pending actions, agent questions, wakeups,
        # whiteboard + snapshots, captured agent session) are left
        # untouched in the DB so they remain available for audit; the
        # search-index rows, workspace directory, and per-chat agent
        # homes (local checkout state, not audit history) are still
        # cleaned up post-commit by ChatSessionCleanupJob on the worker
        # (the web pod doesn't mount the workspace PVC). Soft deletion also
        # requests termination of any active agent before cleanup can run.
        def destroy
          chat_session = find_chat_session
          return unless require_chat_owner(chat_session, action: "delete")

          chat_session.soft_delete_by!(Current.user)
          request_chat_process_kill!(chat_session, kinds: %w[agent chat_prepare])

          render json: { message: "Chat archived." }
        end

        def clear_messages
          chat_session = find_chat_session
          return unless require_chat_owner(chat_session, action: "clear")

          ApplicationRecord.transaction do
            chat_session.messages.active.update_all(deleted_at: Time.current, deleted_by_user_id: Current.user.id)
            chat_session.context_checkpoints.delete_all
            ChatMediaLibrary.remove_materialized_inline_images!(chat_session)
            chat_session.chat_queued_messages.destroy_all
            chat_session.update!(last_message_at: nil, stop_requested_at: nil)
          end

          render json: chat_mutation_payload(chat_session, message: "Chat history cleared.", include: :queued_messages).merge(
            messages: [],
            has_more_older: false
          )
        end

        def mark_read
          chat_session = find_chat_session
          update_chat_read_at(chat_session, Time.current)

          render json: { chat: chat_nav_json(chat_session.reload) }
        end

        def mark_unread
          chat_session = find_chat_session
          update_chat_read_at(chat_session, nil)

          render json: { chat: chat_nav_json(chat_session.reload) }
        end

        def hide
          chat_session = find_chat_session
          current_participant_for(chat_session).update!(hidden_at: Time.current)
          render json: { message: "Chat hidden.", chat: chat_nav_json(chat_session.reload) }
        end

        def unhide
          chat_session = find_chat_session
          current_participant_for(chat_session).update!(hidden_at: nil)
          render json: { message: "Chat restored.", chat: chat_nav_json(chat_session.reload) }
        end

        def update_chat_read_at(chat_session, timestamp)
          participant = current_participant_for(chat_session) || chat_session.chat_participants.find_or_create_by!(user: Current.user) do |new_participant|
            new_participant.role = chat_session.user_id == Current.user.id ? "owner" : "member"
          end
          participant.update_columns(last_read_at: timestamp)
        end
        private :update_chat_read_at

        def enqueue_message
          chat_session = find_chat_session
          text = message_text
          if text.blank? && !message_has_attachments?
            render_error("validation_failed", t("api.chats.errors.message_blank"), status: :unprocessable_content)
            return
          end
          content = message_content(text)
          return if performed?

          queued_message = chat_session.chat_queued_messages.create!(
            content: content.merge(ChatQueuedMessage::INTERNAL_SENDER_USER_ID_KEY => Current.user.id),
            client_idempotency_key: params[:client_idempotency_key]
          )
          chat_session.touch
          notice = "Message queued."

          # Promotion owns the idle decision under the chat row lock.  An
          # unlocked check here can cross the turn-finisher's promotion: the
          # finisher sees no queued row, then this stale instance still sees a
          # turn in flight, leaving the newly queued message stranded.
          if ChatQueuedMessagePromoter.deliver_one_if_idle!(chat_session)
            if (chat_session.title.blank? || chat_session.title_auto_fallback?) && (title_message = first_user_message(chat_session))
              enqueue_chat_title(chat_session, title_message)
            end
            notice = "Message sent." if queued_message.reload.delivered_at?
          end

          # The queued list is the state this write changed, and the composer
          # merges only the slices a response carries -- without it a message
          # queued while the agent is busy stays invisible until the next
          # refetch. Its sibling update and delete actions include it already.
          render json: chat_mutation_payload(chat_session, message: notice, include: :queued_messages)
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked, ActiveRecord::StatementTimeout, SolidQueue::Job::EnqueueError => e
          raise unless transient_chat_lock_error?(e)

          render_temporary_chat_lock_error
        end

        def create_scheduled_message
          chat_session = find_chat_session
          body = params.dig(:scheduled_message, :body).to_s.strip
          fire_at = Time.zone.parse(params.dig(:scheduled_message, :fire_at).to_s)

          if body.blank?
            render_error("validation_failed", t("api.chats.errors.message_blank"), status: :unprocessable_content)
            return
          end

          unless fire_at
            render_error("validation_failed", t("api.chats.errors.fire_at_required"), status: :unprocessable_content)
            return
          end

          if fire_at <= Time.current
            render_error("validation_failed", t("api.chats.errors.fire_at_future"), status: :unprocessable_content)
            return
          end

          scheduled_message = chat_session.scheduled_messages.create!(
            user: Current.user,
            body: body,
            fire_at: fire_at
          )

          render json: {
            id: scheduled_message.id,
            body: scheduled_message.body,
            fire_at: scheduled_message.fire_at.iso8601,
            message: "Message scheduled."
          }, status: :created
        rescue ArgumentError
          render_error("validation_failed", t("api.chats.errors.fire_at_invalid"), status: :unprocessable_content)
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def update_queued_message
          chat_session = find_chat_session
          queued_message = chat_session.queued_messages.find(params[:queued_message_id])
          text = message_text
          existing = queued_message.draft_content.to_message_content
          if text.blank? && !queued_message.carries_media?
            render_error("validation_failed", t("api.chats.errors.message_blank"), status: :unprocessable_content)
            return
          end

          # Edit only the note text; PRESERVE the media (video_walkthrough_id /
          # source / attachments) so editing a media-carrying queued message —
          # e.g. adding a note to a pending walkthrough turn — doesn't discard it
          # and silently drop the handoff on promotion.
          queued_message.update!(content: existing.merge("text" => text))
          render json: chat_mutation_payload(chat_session, message: "Queued message updated.", include: :queued_messages)
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def destroy_queued_message
          chat_session = find_chat_session
          queued_message = chat_session.queued_messages.find(params[:queued_message_id])
          queued_message.destroy!

          render json: chat_mutation_payload(chat_session, message: "Queued message deleted.", include: :queued_messages)
        end

        def create_scratchpad_item
          chat_session = find_chat_session
          draft = scratchpad_draft_content
          return if performed?

          unless draft.present?
            render_error("validation_failed", t("api.chats.errors.content_blank"), status: :unprocessable_content)
            return
          end

          max_position = chat_session.scratchpad_items.maximum(:position) || -1
          chat_session.scratchpad_items.create!(content: draft.to_scratchpad_content, position: max_position + 1)

          render json: chat_mutation_payload(chat_session, message: "Scratch pad item added.", include: :scratchpad_items)
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def update_scratchpad_item
          chat_session = find_chat_session
          item = chat_session.scratchpad_items.find(params[:item_id])
          draft = scratchpad_draft_content(existing: item.draft_content)
          return if performed?

          unless draft.present?
            render_error("validation_failed", t("api.chats.errors.content_blank"), status: :unprocessable_content)
            return
          end

          item.update!(content: draft.to_scratchpad_content)
          render json: chat_mutation_payload(chat_session, message: "Scratch pad item updated.", include: :scratchpad_items)
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def destroy_scratchpad_item
          chat_session = find_chat_session
          item = chat_session.scratchpad_items.find(params[:item_id])
          item.destroy!

          render json: chat_mutation_payload(chat_session, message: "Scratch pad item deleted.", include: :scratchpad_items)
        end

        def reorder_scratchpad_items
          chat_session = find_chat_session
          ids = Array(params[:ids]).map { |id| Integer(id, exception: false) }.compact
          if ids.blank?
            render_error("validation_failed", t("api.chats.errors.ids_required"), status: :unprocessable_content)
            return
          end

          items = chat_session.scratchpad_items.where(id: ids).index_by(&:id)
          if items.size != ids.size
            render_error("not_found", t("api.chats.errors.scratchpad_items_not_found"), status: :not_found)
            return
          end

          ids.each_with_index do |id, position|
            items[id].update_columns(position: position)
          end

          chat_session.broadcast_controls
          render json: chat_mutation_payload(chat_session, message: "Scratch pad items reordered.", include: :scratchpad_items)
        end

        def answer_agent_question
          chat_session = find_chat_session
          question = chat_session.agent_questions.find(params[:agent_question_id])
          if question.response_chat_session_id
            return unless require_chat_owner(chat_session, action: "answer delegated questions")
          end

          answers = agent_question_answers_param
          if answers.blank?
            render_error("validation_failed", t("api.chats.errors.answers_blank"), status: :unprocessable_content)
            return
          end

          if question.answer_and_record!(answers, sender_user: Current.user)
            render json: chat_mutation_payload(chat_session, message: "Answer submitted.", include: :agent_questions)
          else
            render_error("validation_failed", t("api.chats.errors.question_inactive"), status: :unprocessable_content)
          end
        end

        def close_preview_panel
          chat_session = find_chat_session
          panel = chat_session.preview_panels.mockups.find(params[:panel_id])
          title = panel.title
          PreviewPanel::Service.new(panel).close!

          render json: chat_mutation_payload(
            chat_session,
            message: "#{title} closed.",
            include: [ :workspace_tabs, :plugin_contributions ]
          )
        end

        def export_preview_panel
          chat_session = find_chat_session
          panel = chat_session.preview_panels.mockups.find(params[:panel_id])
          version = params[:v].present? ? panel.preview_panel_versions.find_by(id: params[:v]) : panel.current_version
          return render_error("not_found", t("api.chats.errors.preview_version_not_found"), status: :not_found) unless version

          send_data(
            PreviewPanel::ZipExporter.new(version).call,
            filename: "#{panel.title.parameterize.presence || 'preview'}.zip",
            type: "application/zip",
            disposition: "attachment"
          )
        end

        def preview_panel_file
          chat_session = preview_panel_access_chat_session
          return if performed?

          panel = chat_session.preview_panels.mockups.find(params[:panel_id])
          version = params[:v].present? ? panel.preview_panel_versions.find_by(id: params[:v]) : panel.current_version
          return render_error("not_found", t("api.chats.errors.preview_version_not_found"), status: :not_found) unless version

          file_path = params[:path].to_s
          attachment = version.file_for(file_path)
          return render_error("not_found", t("api.chats.errors.preview_file_not_found"), status: :not_found) unless attachment

          content_type = Marcel::MimeType.for(name: attachment.blob.metadata["relative_path"].to_s)
          if ActiveModel::Type::Boolean.new.cast(params[:raw])
            send_secure_blob attachment.blob, immutable: params[:v].present?
            return
          end

          if preview_panel_text_content_type?(content_type, file_path)
            render json: { content: attachment.download.force_encoding(Encoding::UTF_8), binary: false, too_large: false, content_type: content_type }
          else
            render json: { content: nil, binary: true, too_large: false, content_type: content_type }
          end
        end

        def update_preview_panel
          chat_session = find_chat_session
          panel = chat_session.preview_panels.mockups.find(params[:panel_id])
          visibility = (params.dig(:preview_panel, :visibility).presence || params[:visibility]).to_s

          unless PreviewPanel::VISIBILITIES.include?(visibility)
            render_error("validation_failed", t("api.chats.errors.invalid_visibility", visibilities: PreviewPanel::VISIBILITIES.join(", ")), status: :unprocessable_content)
            return
          end

          PreviewPanel::Service.new(panel).update_visibility!(visibility)

          render json: chat_mutation_payload(
            chat_session,
            message: panel.public? ? "#{panel.title} is now public." : "#{panel.title} is now private.",
            include: [ :workspace_tabs, :plugin_contributions ]
          )
        end

        # Mints a short-lived PreviewPanel::AccessToken for the chat frontend
        # to append to the panel iframe's src. Authorization mirrors whatever
        # already decides a chat is viewable (see #preview_panel_access_chat_session)
        # rather than a new membership rule, so future group-chat participation
        # inherits this automatically.
        def preview_panel_token
          chat_session = preview_panel_access_chat_session
          return if performed?

          panel = chat_session.preview_panels.mockups.find(params[:panel_id])

          version = params[:version_id].present? ? panel.preview_panel_versions.find_by(id: params[:version_id]) : panel.current_version
          if params[:version_id].present? && version.nil?
            render_error("not_found", t("api.chats.errors.preview_version_not_found"), status: :not_found)
            return
          end

          if panel.explicit_mode_required? && !PreviewSession::Policy::MODES.include?(params[:mode].to_s)
            render_error("preview_mode_required", t("api.chats.errors.preview_mode_required"), status: :unprocessable_content)
            return
          end

          token = PreviewSession::TokenMinter.issue(user: Current.user, panel: panel, version: version, mode: params[:mode], viewer_id: params[:viewer_id])
          render json: {
            token: token,
            url: panel.preview_session_url(ENV.fetch("SYRUS_PREVIEW_BASE_DOMAIN", "lvh.me"), PreviewPanel::AccessToken.session_id_for(token), scheme: request.scheme),
            expires_in: PreviewPanel::AccessToken::TTL.to_i,
            allow: PreviewSession::Policy.for(PreviewPanel::AccessToken.mode_for(token), devices: PreviewPanel::AccessToken.devices_for(token)).iframe_allow
          }
        end

        def create_bookmark
          chat_session = find_chat_session
          message = params[:message_id].present? ? chat_session.active_messages.find(params[:message_id]) : chat_session.active_messages.order(:created_at, :id).last
          unless message
            render_error("validation_failed", t("api.chats.errors.empty_chat_bookmark"), status: :unprocessable_content)
            return
          end

          kind = params.dig(:chat_bookmark, :kind).presence_in(ChatBookmark::KINDS) || "manual"
          bookmark = message.bookmarks.create!(label: bookmark_label, kind: kind)

          render json: chat_mutation_payload(chat_session, message: "Bookmarked #{bookmark.label}.", include: :bookmarks)
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def bookmarks
          chat_session = find_chat_session
          render json: {
            bookmarks: PerformanceLogging.phase("chat_bookmarks_payload", chat_id: chat_session.id) { bookmarks_json(chat_session) }
          }
        end

        def create_pin
          chat_session = find_chat_session
          message = chat_session.messages.find(params[:message_id])
          unless message.pinnable?
            render_error("validation_failed", t("api.chats.errors.message_not_pinnable"), status: :unprocessable_content)
            return
          end

          message.pins.create!

          render json: chat_mutation_payload(chat_session, message: "Message pinned.").merge(pins: pins_json(chat_session))
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def destroy_pin
          chat_session = find_chat_session
          message = chat_session.messages.find(params[:message_id])
          message.pins.destroy_all

          render json: chat_mutation_payload(chat_session, message: "Message unpinned.").merge(
            pins: pins_json(chat_session)
          )
        end

        def pins
          chat_session = find_chat_session
          render json: {
            pins: PerformanceLogging.phase("chat_pins_payload", chat_id: chat_session.id) { pins_json(chat_session) }
          }
        end

        def confirm_pending_action
          chat_session = find_chat_session
          pending_action = find_pending_action(chat_session)

          if pending_action.enqueue_confirmation!(user: Current.user)
            render json: chat_mutation_payload(chat_session, message: pending_action_confirmed_notice(pending_action), include: [ :pending_actions, :pending_action_groups ])
          else
            render_error("validation_failed", t("api.chats.errors.pending_action_inactive"), status: :unprocessable_content)
          end
        rescue ActiveRecord::RecordInvalid => e
          message = e.record.errors.full_messages.to_sentence.presence || t("api.chats.errors.pending_action_confirmation_failed")
          render_error("validation_failed", message, status: :unprocessable_content)
        rescue ArgumentError => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        end

        def decide_authorization_item
          chat_session = find_chat_session
          pending_action = find_pending_action(chat_session)
          item = pending_action.authorization_items.find(params[:item_id])
          Permissions::AuthorizationDecision.new(
            request: pending_action, item:, user: Current.user
          ).call(decision: params.require(:decision))

          render json: chat_mutation_payload(chat_session, message: t("api.chats.messages.authorization_item_decided"), include: :pending_actions)
        rescue ActiveRecord::RecordInvalid, ArgumentError => e
          message = e.respond_to?(:record) ? e.record.errors.full_messages.to_sentence : e.message
          render_error("validation_failed", message, status: :unprocessable_content)
        end

        def smart_decide_authorization_item
          chat_session = find_chat_session
          pending_action = find_pending_action(chat_session)
          item = pending_action.authorization_items.find(params[:item_id])
          Permissions::AuthorizationDecision.new(request: pending_action, item:, user: Current.user)
            .call(decision: "approved", smart: { duration: params.require(:duration).to_s, digest: params[:digest].to_s,
                                               prefix: params[:prefix].presence, breadth: params[:breadth].presence })

          render json: chat_mutation_payload(chat_session, message: t("api.chats.messages.authorization_item_decided"), include: :pending_actions)
        rescue Permissions::SmartDecision::AlreadyDecided, Permissions::RuleDraft::Stale => e
          render_error("stale_permission_decision", e.message, status: :conflict)
        rescue Permissions::RuleDraft::Invalid, ActiveRecord::RecordInvalid, ArgumentError => e
          message = e.respond_to?(:record) ? e.record.errors.full_messages.to_sentence : e.message
          render_error("validation_failed", message, status: :unprocessable_content)
        end

        def update_pending_action
          chat_session = find_chat_session
          pending_action = find_pending_action(chat_session)
          unless pending_action.pending? && pending_action.action == "create_coworker"
            render_error("validation_failed", t("api.chats.errors.pending_action_inactive"), status: :unprocessable_content)
            return
          end

          pending_action.update!(payload: pending_action.payload.to_h.merge("about" => params[:about].to_s.strip.presence))
          render json: chat_mutation_payload(chat_session, message: t("api.chats.messages.coworker_about_updated"), include: :pending_actions)
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def destroy_pending_action
          chat_session = find_chat_session
          pending_action = find_pending_action(chat_session)
          # A confirmation whose worker stopped leaves the action in
          # `confirming`, which is neither rejectable nor terminal -- so this
          # endpoint had no branch that could clear it and the card's own
          # dismiss control answered false. Record the stall first; that makes
          # it terminal and the dismissal below applies normally.
          pending_action.fail_stalled_confirmation!
          rejection = pending_action.pending? && pending_action.action_type != "schedule_recurring"
          dismissal = pending_action.terminal? || pending_action.dismissed?
          result = if rejection
            pending_action.reject!(user: Current.user)
          elsif dismissal
            pending_action.dismiss!(user: Current.user)
          else
            pending_action.cancel!(user: Current.user)
          end

          if result
            message = rejection ? "Pending action rejected." : dismissal ? "Pending action hidden." : "Pending action cancelled."
            render json: chat_mutation_payload(chat_session, message: message, include: [ :pending_actions, :pending_action_groups ]).merge(
              pending_action_outcome: {
                id: pending_action.id,
                action: pending_action.action.presence || pending_action.action_type,
                state: pending_action.state,
                execution_status: pending_action.execution_status,
                execution_error: pending_action.execution_error,
                dismissed_at: pending_action.dismissed_at&.iso8601
              }
            )
          else
            render_error("validation_failed", t("api.chats.errors.pending_action_inactive"), status: :unprocessable_content)
          end
        end

        def confirm_pending_action_group
          chat_session = find_chat_session
          group = find_pending_action_group(chat_session)

          if group.confirm_all!(user: Current.user)
            render json: chat_mutation_payload(chat_session, message: pending_action_group_confirmed_notice(group), include: [ :pending_actions, :pending_action_groups ])
          else
            render_error("validation_failed", t("api.chats.errors.pending_action_group_inactive"), status: :unprocessable_content)
          end
        end

        def reject_pending_action_group
          chat_session = find_chat_session
          group = find_pending_action_group(chat_session)

          if group.reject_all!(user: Current.user)
            render json: chat_mutation_payload(chat_session, message: pending_action_group_rejected_notice(group), include: [ :pending_actions, :pending_action_groups ])
          else
            render_error("validation_failed", t("api.chats.errors.pending_action_group_inactive"), status: :unprocessable_content)
          end
        end

        def destroy_pending_action_group
          chat_session = find_chat_session
          group = find_pending_action_group(chat_session)

          if group.dismiss!
            render json: chat_mutation_payload(chat_session, message: "Pending action group dismissed.", include: [ :pending_actions, :pending_action_groups ])
          else
            render_error("validation_failed", t("api.chats.errors.pending_action_group_unresolved"), status: :unprocessable_content)
          end
        end

        def confirm_proposal
          chat_session = find_chat_session
          proposal = find_proposal(chat_session)
          if proposal.confirmed?
            render_error("validation_failed", t("api.chats.errors.proposal_already_confirmed"), status: :unprocessable_content)
            return
          end

          unless proposal.proposed?
            render_error("validation_failed", t("api.chats.errors.proposal_inactive"), status: :unprocessable_content)
            return
          end

          if product_owner_proposal_adds_jobs_to_epics?(proposal)
            render_error("forbidden", PRODUCT_OWNER_EPIC_JOB_MESSAGE, status: :forbidden)
            return
          end

          result = nil
          epic_started = false
          confirmation_message = nil
          ApplicationRecord.transaction do
            if params.key?(:route_to_backlog)
              proposal.update!(route_to_backlog: route_to_backlog_confirmation_value(proposal))
            end

            result = if proposal.epic_bundle?
              ChatEpicProposalMaterializer.new(user: Current.user).file!(proposal)
            else
              ChatProposalFiler.new(user: Current.user, repository: proposal.effective_repository).file!([ proposal ])
            end
            epic_started = maybe_start_confirmed_epic!(proposal, result)

            confirmation_message = chat_session.messages.create!(
              role: "system",
              content: proposal_outcome_control_content(
                proposal.reload,
                text: proposal_confirmation_text(proposal, result, epic_started: epic_started),
                outcome: :confirmed
              ),
              skip_turn_trigger: true
            )
          end
          notify_agent_of_proposal_outcome(confirmation_message)
          publish_goal_proposal_confirmed_event(proposal.reload, result)
          broadcast_proposal_updated(chat_session, proposal.reload)

          render json: proposal_action_payload(
            chat_session,
            proposal.reload,
            confirmation_message,
            message: proposal_confirmed_notice(proposal, result, epic_started: epic_started)
          )
        rescue Epic::NotStartable => e
          render_error("epic_not_startable", e.message, status: :unprocessable_content)
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        rescue ArgumentError => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        end

        def reject_proposal
          chat_session = find_chat_session
          proposal = find_proposal(chat_session)

          if proposal.proposed?
            proposal.transaction do
              now = Time.current
              proposal.update!(state: "rejected", rejected_at: now)
              proposal.child_proposals.where(state: "proposed").update_all(
                state: "rejected",
                rejected_at: now
              )
            end
            rejection_message = chat_session.messages.create!(
              role: "system",
              content: proposal_outcome_control_content(
                proposal,
                text: proposal_rejection_text(proposal),
                outcome: :rejected
              ),
              skip_turn_trigger: true
            )
            notify_agent_of_proposal_outcome(rejection_message)
            broadcast_proposal_updated(chat_session, proposal.reload)
            render json: proposal_action_payload(chat_session, proposal.reload, rejection_message, message: "Proposal rejected.")
          else
            render_error("validation_failed", t("api.chats.errors.proposal_inactive"), status: :unprocessable_content)
          end
        end

        def update_proposal
          chat_session = find_chat_session
          proposal = find_proposal(chat_session)

          unless proposal.proposed?
            render_error("validation_failed", t("api.chats.errors.proposal_inactive"), status: :unprocessable_content)
            return
          end

          attrs = proposal_update_params
          ApplicationRecord.transaction do
            proposal.lock!
            raise ArgumentError, t("api.chats.errors.proposal_inactive") unless proposal.proposed?

            unless attrs.keys.intersect?(%w[dependency_requirements dependency_slugs depends_on_job_ids])
              attrs[:dependency_slugs] = proposal.dependencies.pluck(:slug)
              attrs[:depends_on_job_ids] = proposal.depends_on_job_ids
            end
            raw_dependency_requirements = if attrs.key?(:dependency_requirements)
              attrs[:dependency_requirements]
            else
              preserved_dependency_requirements_for_edit(
                proposal,
                depends_on_job_ids: Array(attrs[:depends_on_job_ids]),
                dependency_slugs: Array(attrs[:dependency_slugs])
              )
            end
            dependency_requirements = ProposalJobDependencyRequirements.normalize(
              raw_dependency_requirements,
              depends_on_job_ids: Array(attrs[:depends_on_job_ids]),
              depends_on_slugs: proposal.direct_job_proposal? ? Array(attrs[:dependency_slugs]) : []
            )
            depends_on_job_ids = dependency_requirements.filter_map { |requirement| requirement["job_id"] }
            dependency_slugs = Array(attrs[:dependency_slugs]) | dependency_requirements.filter_map { |requirement| requirement["proposal_slug"] }
            depends_on_job_ids = dependency_ids!(Job.visible_to(Current.user), depends_on_job_ids, "depends_on_job_ids")
            depends_on_epic_ids = dependency_ids!(
              Current.user.epics, Array(attrs.fetch(:depends_on_epic_ids, proposal.depends_on_epic_ids)), "depends_on_epic_ids"
            )
            parent = proposal.parent_proposal
            target_id = attrs.fetch(:target_epic_id, proposal.target_epic_id)
            ProposalJobDependencyRequirements.validate!(
              user: Current.user, chat_session: chat_session, requirements: dependency_requirements,
              target_epic_id: parent&.target_epic_id || Integer(target_id, exception: false),
              sibling_slugs: parent ? parent.child_proposals.proposed.pluck(:slug) : []
            )
            validate_proposal_dependency_targets!(Current.user.epics.where(id: depends_on_epic_ids))
            update_attrs = {
              title: attrs[:title],
              body: attrs[:body],
              depends_on_job_ids: depends_on_job_ids,
              dependency_requirements: dependency_requirements,
              depends_on_epic_ids: depends_on_epic_ids
            }
            update_attrs[:media_ids] = Array(attrs[:media_ids]).reject(&:blank?) if attrs.key?(:media_ids)
            update_attrs[:target_epic_id] = attrs[:target_epic_id].presence if attrs.key?(:target_epic_id)
            update_attrs[:route_to_backlog] = route_to_backlog_update_value(proposal, attrs) if attrs.key?(:route_to_backlog)
            proposal.update!(update_attrs)
            rebuild_proposal_dependencies!(chat_session, proposal, dependency_slugs)
            proposal.reset_to_proposed_after_edit!
          end

          broadcast_proposal_updated(chat_session, proposal.reload)
          render json: chat_mutation_payload(chat_session, message: "Proposal updated.").merge(
            proposal: ::App::ChatMessagePayload.proposal(proposal, chat_session: chat_session, repository: chat_session.repository)
          )
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        rescue ArgumentError => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        end

        def media
          chat_session = find_chat_session
          ChatMediaLibrary.materialize_inline_images!(chat_session)
          image_offset = non_negative_offset(params[:chat_images_offset])
          artifact_offset = non_negative_offset(params[:typed_artifacts_offset])

          image_scope = chat_session.attached_repository_documents
                                    .joins(file_attachment: :blob)
                                    .with_attached_file
                                    .where(kind: "file")
                                    .where(active_storage_blobs: { content_type: media_thumbnail_content_types })
                                    .order(:created_at, :id)
          image_page = image_scope.offset(image_offset).limit(MEDIA_PAGE_SIZE + 1).to_a
          image_has_more = image_page.length > MEDIA_PAGE_SIZE
          chat_images = image_page.first(MEDIA_PAGE_SIZE).map do |doc|
            {
              id: doc.id,
              title: doc.title,
              filename: doc.filename,
              content_type: doc.content_type,
              image_url: "/api/v1/app/chats/#{chat_session.id}/media/chat_images/#{doc.id}/file",
              thumbnail_url: "/api/v1/app/chats/#{chat_session.id}/media/chat_images/#{doc.id}/thumbnail"
            }
          end

          artifacts = TypedArtifactRenderer.enrich(chat_session.artifact("typed_artifacts"))
          artifact_page = artifacts.slice(artifact_offset, MEDIA_PAGE_SIZE + 1) || []
          artifact_has_more = artifact_page.length > MEDIA_PAGE_SIZE
          typed_artifacts = artifact_page.first(MEDIA_PAGE_SIZE).map { |entry| entry.except("payload") }

          render json: {
            chat_images: chat_images,
            typed_artifacts: typed_artifacts,
            pagination: {
              chat_images: media_pagination(image_offset, chat_images.length, image_has_more),
              typed_artifacts: media_pagination(artifact_offset, typed_artifacts.length, artifact_has_more)
            }
          }.merge(ChatMediaSources.panel(chat_session: chat_session))
        end

        def media_typed_artifact
          chat_session = find_chat_session
          artifact = TypedArtifactRenderer.enrich(chat_session.artifact("typed_artifacts"))
                                           .find { |entry| entry["type"] == params[:artifact_type] }
          raise ActiveRecord::RecordNotFound, "Chat artifact not found" unless artifact

          render json: { typed_artifact: artifact }
        end

        def media_thumbnail_content_types
          Document::ACCEPTED_IMAGE_CONTENT_TYPES & ActiveStorage.variable_content_types
        end

        def media_chat_image_thumbnail
          document = find_chat_media_image
          raise ActiveRecord::RecordNotFound, "Chat image thumbnail not available" unless document.file.variable?

          representation = document.file.variant(resize_to_limit: [ 480, 480 ]).processed

          send_secure_file(
            representation.download,
            filename: document.filename || "image",
            type: document.content_type || "application/octet-stream"
          )
        end

        def media_chat_image
          document = find_chat_media_image

          send_secure_blob(document.file.blob, immutable: true)
        end

        def find_chat_media_image
          chat_session = find_chat_session
          document = chat_session.attached_repository_documents.with_attached_file.where(kind: "file").find(params[:document_id])
          raise ActiveRecord::RecordNotFound, "Chat image not found" unless document.content_type.to_s.start_with?("image/")
          raise ActiveRecord::RecordNotFound, "Chat image file not found" unless document.file.attached?

          document
        end

        def non_negative_offset(value)
          [ Integer(value, exception: false) || 0, 0 ].max
        end

        def media_pagination(offset, count, has_more)
          { offset: offset, limit: MEDIA_PAGE_SIZE, has_more: has_more, next_offset: has_more ? offset + count : nil }
        end

        def cancel_coding_checkout
          chat_session = find_chat_session
          unless Feature.coding_mode_enabled?
            render_error("feature_disabled", t("api.chats.errors.coding_mode_disabled"), status: :not_found)
            return
          end

          repository = chat_session.repository
          unless repository
            render_error("not_found", t("api.chats.errors.repository_not_attached"), status: :not_found)
            return
          end

          JobCodingMode::CancelTakeover.call(chat_session: chat_session, repository: repository)
          # Cancelling the takeover also cancels the handoff's pending actions,
          # so the response has to carry the list it just changed -- otherwise
          # the cards it cancelled stay on screen until the next refetch.
          render json: chat_mutation_payload(
            chat_session,
            message: "Coding checkout cancelled.",
            include: [ :attached_coding_job, :pending_actions ]
          )
        rescue ActiveRecord::RecordNotFound
          raise
        rescue JobCodingMode::CancelTakeover::Error => e
          render_error("not_found", e.message, status: :not_found)
        rescue StandardError => e
          render_error("server_error", t("api.chats.errors.coding_checkout_cancel_failed", error: e.message), status: :internal_server_error)
        end

        def create_coding_handoff
          chat_session = find_chat_session
          unless Feature.coding_mode_enabled?
            render_error("feature_disabled", t("api.chats.errors.coding_mode_disabled"), status: :not_found)
            return
          end

          unless chat_session.coding?
            render_error("validation_failed", t("api.chats.errors.coding_handoff_mode_required"), status: :unprocessable_content)
            return
          end

          job = attached_coding_job(chat_session)
          unless job&.coding? && job.linked_chat_id == chat_session.id
            render_error("not_found", t("api.chats.errors.coding_job_not_attached"), status: :not_found)
            return
          end

          if chat_session.coding_checkout_uncommitted?
            render_error("validation_failed", t("api.chats.errors.coding_checkout_dirty"), status: :unprocessable_content)
            return
          end

          if chat_session.pending_actions.where(action: "emergency_land", state: %w[queued pending confirming failed]).detect { |action| action.payload.to_h["job_id"].to_i == job.id }
            render_error("validation_failed", t("api.chats.errors.emergency_land_pending"), status: :unprocessable_content)
            return
          end

          chat_session.pending_actions.pending.where(action: "complete_implement_step").detect { |action| action.payload.to_h["job_id"].to_i == job.id } ||
            chat_session.pending_actions.create!(
              action: "complete_implement_step",
              state: "pending",
              payload: coding_handoff_payload(job, chat_session),
              requested_by: "operator"
            )

          render json: chat_mutation_payload(chat_session, message: "Implementation handoff is pending confirmation.", include: :pending_actions)
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        rescue ActiveRecord::RecordNotFound
          raise
        rescue StandardError => e
          render_error("server_error", t("api.chats.errors.coding_handoff_failed", error: e.message), status: :internal_server_error)
        end

        # Read-only file tree; intentionally not gated behind
        # Feature.coding_mode_enabled? or a coding_checkout_branch (only
        # writable Coding Mode checkouts set that column) so a planning-mode
        # chat can browse an attached repository too. proxy_to_coding_relay_response
        # already returns nil (=> render_coding_relay_unavailable!) when no
        # checkout has produced relay credentials yet, for either mode.
        def coding_files
          chat_session = find_chat_session

          unless chat_session.repository
            render_error("not_found", t("api.chats.errors.repository_not_attached"), status: :not_found)
            return
          end

          relay_params = {}
          relay_params[:ref] = params[:ref].to_s.strip if params[:ref].present?

          relay_response = proxy_to_coding_relay_response(chat_session, "files", params: relay_params)
          if relay_response.nil?
            render_coding_relay_unavailable!(chat_session)
            return
          end

          status, result = relay_response
          unless status == 200
            render_error("not_found", t("api.chats.errors.coding_checkout_unavailable"), status: :not_found)
            return
          end

          render_relay_json(result, max_bytes: CODING_TREE_MAX_BYTES)
        end

        def coding_relay_refresh
          chat_session = find_chat_session
          unless chat_session.repository
            render_error("not_found", t("api.chats.errors.repository_not_attached"), status: :not_found)
            return
          end

          unless schedule_coding_relay_refresh!(chat_session, force: true)
            render_coding_relay_unavailable!(chat_session)
            return
          end

          render json: { status: "queued", attempt: chat_session.reload.coding_relay_refresh_attempt.to_i + 1 }, status: :accepted
        end

        def coding_commits
          chat_session = find_chat_session
          unless Feature.coding_mode_enabled?
            render_error("feature_disabled", t("api.chats.errors.coding_mode_disabled"), status: :not_found)
            return
          end

          unless chat_session.repository
            render_error("not_found", t("api.chats.errors.repository_not_attached"), status: :not_found)
            return
          end

          if chat_session.coding_checkout_branch.blank?
            render_error("not_found", t("api.chats.errors.coding_checkout_inactive"), status: :not_found)
            return
          end

          relay_response = proxy_to_coding_relay_response(chat_session, "commits")
          if relay_response.nil?
            render_coding_relay_unavailable!(chat_session)
            return
          end

          status, result = relay_response
          unless status == 200
            render_error("not_found", t("api.chats.errors.coding_checkout_unavailable"), status: :not_found)
            return
          end

          render_relay_json(result)
        end

        # Read-only file content counterpart to #coding_files -- see that
        # method's comment for why this isn't gated on Feature.coding_mode_enabled?
        # or coding_checkout_branch.
        def coding_file
          chat_session = find_chat_session

          unless chat_session.repository
            render_error("not_found", t("api.chats.errors.repository_not_attached"), status: :not_found)
            return
          end

          file_path = params[:path].to_s.strip
          if file_path.blank?
            render_error("validation_failed", t("api.chats.errors.path_required"), status: :unprocessable_content)
            return
          end

          relay_params = { path: file_path }
          relay_params[:ref] = params[:ref].to_s.strip if params[:ref].present?

          relay_response = proxy_to_coding_relay_response(chat_session, "file", params: relay_params)
          if relay_response.nil?
            render_coding_relay_unavailable!(chat_session)
            return
          end

          status, result = relay_response
          unless status == 200
            render_error("not_found", t("api.chats.errors.coding_file_not_found"), status: :not_found)
            return
          end

          render_relay_json(result, max_bytes: CODING_FILE_MAX_BYTES)
        end

        def coding_file_preview
          chat_session = find_chat_session
          unless chat_session.repository
            render_error("not_found", t("api.chats.errors.repository_not_attached"), status: :not_found)
            return
          end

          file_path = params[:path].to_s.strip
          if file_path.blank?
            render_error("validation_failed", t("api.chats.errors.path_required"), status: :unprocessable_content)
            return
          end

          relay_params = { path: file_path }
          relay_params[:ref] = params[:ref].to_s.strip if params[:ref].present?
          relay_response = proxy_to_coding_relay_response(chat_session, "file-preview", params: relay_params)
          if relay_response.nil?
            render_coding_relay_unavailable!(chat_session)
            return
          end

          status, payload = relay_response
          if status >= 500
            render_coding_relay_unavailable!(chat_session)
            return
          end
          if status == 413
            render_error("payload_too_large", t("api.chats.errors.coding_file_preview_too_large"), status: :content_too_large)
            return
          end
          if status == 403
            render_error("forbidden", t("api.chats.errors.coding_file_preview_forbidden"), status: :forbidden)
            return
          end
          unless status == 200 && payload["content_base64"]
            render_error("not_found", t("api.chats.errors.coding_file_not_found"), status: :not_found)
            return
          end

          inspected = ChatFilePreview.inspect(Base64.strict_decode64(payload["content_base64"]), path: file_path)
          unless inspected
            render_error("unsupported_media_type", t("api.chats.errors.coding_file_preview_unsupported"), status: :unsupported_media_type)
            return
          end

          response.set_header("X-Content-Type-Options", "nosniff")
          content_security_policy = if inspected.content_type == "application/pdf"
            "default-src 'none'; script-src 'none'; object-src 'none'"
          else
            "sandbox; default-src 'none'; style-src 'unsafe-inline'"
          end
          response.set_header("Content-Security-Policy", content_security_policy)
          fresh_when etag: Digest::SHA256.hexdigest(inspected.bytes), public: false
          send_data inspected.bytes, type: inspected.content_type, disposition: "inline" unless performed?
        rescue ArgumentError
          render_error("unsupported_media_type", t("api.chats.errors.coding_file_preview_unsupported"), status: :unsupported_media_type)
        end

        # Opens a checked-in HTML file from the Files workspace as a preview
        # panel served by the shared preview engine. The mode is the user's own
        # choice: an explicit per-preview override, else their stored default
        # for this repository. A default of "ask" with no override is answered
        # with 409 before anything is fetched, so the trusted chrome can prompt.
        def coding_html_preview
          chat_session = find_chat_session
          unless chat_session.repository
            render_error("not_found", t("api.chats.errors.repository_not_attached"), status: :not_found)
            return
          end

          file_path = params[:path].to_s.strip
          if file_path.blank?
            render_error("validation_failed", t("api.chats.errors.path_required"), status: :unprocessable_content)
            return
          end

          mode = RepositoryPreviewPreference.effective_mode(Current.user, chat_session.repository, override: params[:mode])
          if mode.nil?
            render_error("preview_mode_required", t("api.chats.errors.coding_html_preview_mode_required"), status: :conflict)
            return
          end

          relay_params = { path: file_path }
          relay_params[:ref] = params[:ref].to_s.strip if params[:ref].present?
          relay_response = proxy_to_coding_relay_response(chat_session, "html-preview", params: relay_params)
          if relay_response.nil?
            render_coding_relay_unavailable!(chat_session)
            return
          end

          status, payload = relay_response
          return render_coding_relay_unavailable!(chat_session) if status >= 500
          return render_error("payload_too_large", t("api.chats.errors.coding_html_preview_too_large"), status: :content_too_large) if status == 413
          return render_error("forbidden", t("api.chats.errors.coding_html_preview_forbidden"), status: :forbidden) if status == 403
          return render_error("unsupported_media_type", t("api.chats.errors.coding_html_preview_unsupported"), status: :unsupported_media_type) if status == 415
          return render_error("not_found", t("api.chats.errors.coding_file_not_found"), status: :not_found) unless status == 200

          result = ChatHtmlPreview.publish!(chat_session: chat_session, path: file_path, payload: payload)
          render json: {
            panel: PreviewPanel::Payload.new(result.panel, scheme: request.scheme).as_json.merge(execution_mode: mode),
            execution_mode: mode,
            mode_source: PreviewSession::Policy::MODES.include?(params[:mode].to_s) ? "override" : "default",
            revision: result.revision,
            version_id: result.version.id,
            root: result.root,
            entry: result.entry,
            skipped: result.skipped,
            truncated: result.truncated
          }
        rescue ChatHtmlPreview::Rejected
          render_error("payload_too_large", t("api.chats.errors.coding_html_preview_too_large"), status: :content_too_large)
        end

        def coding_diff
          chat_session = find_chat_session
          unless Feature.coding_mode_enabled?
            render_error("feature_disabled", t("api.chats.errors.coding_mode_disabled"), status: :not_found)
            return
          end

          unless chat_session.repository
            render json: { diff: "", mode: "cumulative", checkout_branch: nil }
            return
          end

          mode = params[:mode].to_s == "turn" ? :turn : :cumulative
          relay_params = { mode: mode.to_s }
          relay_params[:ref] = params[:ref].to_s.strip if params[:ref].present?
          relay_response = proxy_to_coding_relay_response(chat_session, "diff", params: relay_params)
          if relay_response.nil?
            render_coding_relay_unavailable!(chat_session)
            return
          end

          status, result = relay_response
          if status == 200
            render_relay_json(result, max_bytes: CODING_DIFF_MAX_BYTES)
          else
            render json: { diff: "", mode: mode.to_s, checkout_branch: chat_session.coding_checkout_branch }
          end
        end

        def source_file
          chat_session = find_chat_session
          return unless validate_source_preview_request!(chat_session)

          file_path = params[:path].to_s.strip
          if file_path.blank?
            render_error("validation_failed", t("api.chats.errors.path_required"), status: :unprocessable_content)
            return
          end

          response = proxy_to_coding_relay_response(chat_session, "file", params: { path: file_path })
          render_source_file_response(chat_session, response, missing_message: t("api.chats.errors.repository_file_not_found"))
        end

        def source_file_raw
          chat_session = find_chat_session

          file_path = params[:path].to_s.strip
          if file_path.blank?
            render_error("validation_failed", t("api.chats.errors.path_required"), status: :unprocessable_content)
            return
          end

          if params[:ref].present?
            render_repository_source_file_at_ref(chat_session, file_path, params[:ref].to_s)
            return
          end

          return unless validate_source_preview_request!(chat_session)

          relay_response = proxy_to_coding_relay_response(
            chat_session, "file", params: { path: file_path, repository_id: params[:repository_id] }.compact
          )
          if relay_response.nil?
            schedule_coding_relay_refresh!(chat_session)
            render_error("relay_unavailable", t("api.chats.errors.source_relay_unavailable"), status: :service_unavailable)
            return
          end

          status, result = relay_response
          unless status == 200 && result
            render_error("not_found", t("api.chats.errors.repository_file_not_found"), status: :not_found)
            return
          end

          if result["binary"]
            render plain: "Binary file preview is not available.", status: :unprocessable_content, content_type: "text/plain"
          elsif result["too_large"]
            render plain: "File is too large to preview.", status: :content_too_large, content_type: "text/plain"
          else
            send_secure_file result["content"].to_s,
              type: "text/plain; charset=utf-8",
              filename: File.basename(file_path)
          end
        end

        def render_repository_source_file_at_ref(chat_session, file_path, ref)
          repository = chat_session.repository
          requested_repository_id = params[:repository_id].presence&.to_i
          repository = nil if requested_repository_id && repository&.id != requested_repository_id
          raise ActiveRecord::RecordNotFound unless repository

          content = RepositoryContent.for(repository, user: Current.user)
          blob = content.read_if_present(content.resolve(ref), file_path)
          unless blob
            render_error("not_found", t("api.chats.errors.repository_file_not_found"), status: :not_found)
            return
          end

          fresh_when etag: Digest::SHA256.hexdigest(blob.bytes), public: false
          send_secure_file blob.bytes, filename: File.basename(file_path), type: "text/plain; charset=utf-8" unless performed?
        rescue RepositoryContent::UnknownRevision, RepositoryContent::NotFound
          render_error("not_found", t("api.chats.errors.repository_file_not_found"), status: :not_found)
        rescue RepositoryContent::Error
          render_error("source_unavailable", t("api.chats.errors.source_relay_unavailable"), status: :service_unavailable)
        end
        private :render_repository_source_file_at_ref

        def render_relay_json(payload, max_bytes: nil)
          encoded = ActiveSupport::JSON.encode(payload)
          if max_bytes && encoded.bytesize > max_bytes
            render_error("payload_too_large", t("api.chats.errors.coding_file_preview_too_large"), status: :content_too_large)
            return
          end

          fresh_when etag: Digest::SHA256.hexdigest(encoded), public: false
          render json: payload unless performed?
        end
        private :render_relay_json

        def workspace_file_raw
          chat_session = find_chat_session
          repository = chat_session.repository
          unless repository && repository.owner == params[:owner].to_s && repository.name == params[:repo].to_s
            render_error("not_found", t("api.chats.errors.repository_file_not_found"), status: :not_found)
            return
          end

          file_path, = split_workspace_path_and_line(params[:path].to_s)
          if file_path.blank?
            render_error("validation_failed", t("api.chats.errors.path_required"), status: :unprocessable_content)
            return
          end

          redirect_to "/api/v1/app/chats/#{chat_session.id}/source_file/raw?path=#{ERB::Util.url_encode(file_path)}",
            allow_other_host: false
        end

        def search_proposals
          chat_session = find_chat_session
          query = params[:q].to_s.strip
          scope = chat_session.proposals
          scope = scope.where.not(id: params[:exclude_id]) if params[:exclude_id].present?
          if query.present?
            pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query.downcase)}%"
            scope = scope.where("LOWER(title) LIKE :pattern OR LOWER(slug) LIKE :pattern", pattern: pattern)
          end

          render json: {
            proposals: scope.order(:created_at, :id).limit(10).map { |proposal| proposal_search_json(proposal) }
          }
        end

        def proposal
          chat_session = find_chat_session
          proposal = find_proposal(chat_session)
          render json: { proposal: { id: proposal.id, body: proposal.body } }
        end

        private

        def require_chat_owner(chat_session, action:)
          return true if chat_session.user_id == Current.user.id

          render_error("forbidden", t("api.chats.errors.owner_action_required", action: action), status: :forbidden)
          false
        end

        def visible_chat_scope
          invocation_scoped_chat_scope(Current.user.accessible_chat_sessions)
            .where(chat_participants: { hidden_at: nil })
            .active
        end

        def hidden_chat_scope
          invocation_scoped_chat_scope(Current.user.accessible_chat_sessions)
            .where.not(chat_participants: { hidden_at: nil })
            .active
        end

        def scratchpad_draft_content(existing: nil)
          item_params = params[:scratchpad_item]
          text = if item_params.respond_to?(:key?) && item_params.key?(:content)
            item_params[:content].to_s.strip
          else
            message_text
          end

          attachments = if item_params.respond_to?(:key?) && item_params.key?(:attachments)
            sanitized_attachments(item_params[:attachments])
          elsif params.dig(:chat_message, :attachments).present?
            sanitized_attachments(params.dig(:chat_message, :attachments))
          else
            existing&.attachments || []
          end
          return if performed?

          ChatDraftContent.new(text: text, attachments: attachments)
        end

        # "Private" panel access means "anyone who can already open this
        # chat" — the ordinary chat-ownership check (find_chat_session), or
        # the same share_token ChatSession#share_token / SharedChatsController
        # already treat as proof of chat access. Reusing both here (rather
        # than a new membership rule) means a shared-chat viewer inherits
        # panel access automatically.
        def preview_panel_access_chat_session
          chat_session = invocation_scoped_chat_scope(Current.user.accessible_chat_sessions).active.find_by(id: params[:id])
          return chat_session if chat_session

          share_token = params[:share_token].presence
          if share_token
            chat_session = ChatSession.active.where.not(share_token: nil).find_by(id: params[:id], share_token: share_token)
            return chat_session if chat_session
          end

          render_error("not_found", t("api.chats.errors.not_found"), status: :not_found)
          nil
        end

        # params[:answers] is index-aligned with the question's sub-questions:
        # each entry is either a string (single-select/free-text) or an array
        # of strings (multi-select). Per-entry validation against the
        # matching sub-question happens in ChatAgentQuestion#answer_and_record!.
        def agent_question_answers_param
          raw = params[:answers]
          return [] unless raw.is_a?(Array) || raw.is_a?(ActionController::Parameters)

          Array(raw).map do |entry|
            if entry.is_a?(Array) || entry.is_a?(ActionController::Parameters)
              Array(entry).map(&:to_s)
            else
              entry.to_s
            end
          end
        end

        def validate_source_preview_request!(chat_session)
          unless chat_session.repository
            render_error("not_found", t("api.chats.errors.repository_not_attached"), status: :not_found)
            return false
          end

          if chat_session.coding_relay_address.blank? || chat_session.coding_relay_token.blank?
            schedule_coding_relay_refresh!(chat_session)
            render_error("relay_unavailable", t("api.chats.errors.source_relay_unavailable"), status: :service_unavailable)
            return false
          end

          true
        end

        def render_source_file_response(chat_session, relay_response, missing_message:)
          if relay_response.nil?
            schedule_coding_relay_refresh!(chat_session)
            render_error("relay_unavailable", t("api.chats.errors.source_relay_unavailable"), status: :service_unavailable)
            return
          end

          status, result = relay_response
          case status
          when 200
            render_relay_json(result, max_bytes: CODING_FILE_MAX_BYTES)
          when 422
            render_error("validation_failed", t("api.chats.errors.invalid_source_path"), status: :unprocessable_content)
          when 401
            render_error("relay_unavailable", t("api.chats.errors.source_relay_rejected"), status: :service_unavailable)
          else
            render_error("not_found", missing_message, status: :not_found)
          end
        end

        def preview_panel_text_content_type?(content_type, path)
          PreviewPanel::EntryMetadata.markdown_path?(path) ||
            content_type.start_with?("text/") ||
            %w[application/json application/javascript image/svg+xml].include?(content_type)
        end

        def proxy_to_coding_relay(chat_session, path, params: {})
          status, body = proxy_to_coding_relay_response(chat_session, path, params: params)
          return nil unless status == 200

          body
        end

        def proxy_to_coding_relay_response(chat_session, path, params: {})
          relay_address = chat_session.coding_relay_address
          return nil if relay_address.blank? || chat_session.coding_relay_token.blank?

          query_string = params.merge(session_id: chat_session.id).to_query
          uri = URI("http://#{relay_address}/workspace/#{path}?#{query_string}")

          http = Net::HTTP.new(uri.host, uri.port)
          http.open_timeout = 1
          http.read_timeout = CODING_RELAY_READ_TIMEOUT_SECONDS

          request = Net::HTTP::Get.new(uri)
          request["Authorization"] = "Bearer #{chat_session.coding_relay_token}"

          response = http.request(request)
          body = JSON.parse(response.body)
          if response.code.to_i == 401
            clear_stale_coding_relay!(chat_session)
            return nil
          end
          [ response.code.to_i, body ]
        rescue Net::OpenTimeout, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, SocketError, EOFError, JSON::ParserError
          clear_stale_coding_relay!(chat_session)
          nil
        rescue Net::ReadTimeout, Timeout::Error
          # A relay that accepted the connection is alive but busy. Preserve
          # its registration so transient disk pressure does not turn a slow
          # request into a longer relay-recovery outage.
          nil
        end

        def clear_stale_coding_relay!(chat_session)
          chat_session.update_columns(coding_relay_address: nil, coding_relay_token: nil)
        end

        def schedule_coding_relay_refresh!(chat_session, force: false)
          return false if chat_session.repository_id.blank?
          return true if ChatCodingRelayRefreshJob.in_progress?(chat_session)
          return false if !force && chat_session.coding_relay_refresh_status == "failed"

          cache_key = ChatCodingRelayRefreshJob.refresh_lock_key(chat_session.id)
          enqueued = Rails.cache.write(cache_key, true, unless_exist: true, expires_in: 15.seconds)
          return ChatCodingRelayRefreshJob.in_progress?(chat_session.reload) unless enqueued

          # The queued status carries its own start time, so a refresh that
          # never runs expires (ChatCodingRelayRefreshJob::STATUS_LEASE).
          chat_session.update_columns(
            coding_relay_refresh_status: "queued",
            coding_relay_refresh_failure: nil,
            coding_relay_refresh_started_at: Time.current,
            coding_relay_refresh_finished_at: nil,
            updated_at: Time.current
          )

          storage_key = chat_session.workspace_storage_key
          queued_job = if storage_key.present?
            ChatCodingRelayRefreshJob.set(queue: "resume-#{storage_key}").perform_later(chat_session.id)
          else
            ChatCodingRelayRefreshJob.perform_later(chat_session.id)
          end
          # perform_later answers false, without raising, when the queue refuses
          # the job: record it as failed rather than queued with nothing to run
          # it (F180).
          raise StandardError, "the queue did not accept the coding relay refresh" unless queued_job

          true
        rescue StandardError => e
          message = "#{e.class}: #{e.message}".truncate(2_000)
          chat_session.update_columns(
            coding_relay_refresh_status: "failed",
            coding_relay_refresh_attempt: chat_session.coding_relay_refresh_attempt.to_i + 1,
            coding_relay_refresh_started_at: Time.current,
            coding_relay_refresh_finished_at: Time.current,
            coding_relay_refresh_failure: message,
            updated_at: Time.current
          )
          begin
            Rails.cache.delete(cache_key) if cache_key
          rescue StandardError => cache_error
            Rails.logger.warn("[ChatsController] could not release coding relay refresh lock for chat #{chat_session.id}: #{cache_error.class}: #{cache_error.message}")
          end
          Rails.logger.warn("[ChatsController] could not enqueue coding relay refresh for chat #{chat_session.id}: #{message}")
          false
        end

        def render_coding_relay_unavailable!(chat_session)
          schedule_coding_relay_refresh!(chat_session)
          request.env["syrus.expected_action_controller_failure"] = "coding_relay_unavailable"
          response.set_header("Retry-After", CODING_RELAY_RETRY_AFTER_SECONDS.to_s)
          render json: {
            error: {
              code: "relay_unavailable",
              message: t("api.chats.errors.coding_relay_reconnecting"),
              retry_after: CODING_RELAY_RETRY_AFTER_SECONDS,
              recovery: {
                status: chat_session.reload.coding_relay_refresh_status || "queued",
                attempt: chat_session.coding_relay_refresh_attempt.to_i,
                failed: chat_session.coding_relay_refresh_status == "failed"
              }
            }
          }, status: :service_unavailable
        end

        def split_workspace_path_and_line(path)
          match = path.match(/\A(?<file>.+):(?<line>\d+)\z/)
          return [ match[:file].to_s, match[:line] ] if match

          [ path, nil ]
        end


        def proposal_update_params
          params.require(:proposal).permit(:title, :body, :target_epic_id, :route_to_backlog, dependency_slugs: [], depends_on_job_ids: [], depends_on_epic_ids: [], media_ids: [], dependency_requirements: [ :job_id, :depends_on_job_id, :proposal_slug, :depends_on, :slug, :satisfaction_mode, :required_deployment_stage_name ])
        end

        def preserved_dependency_requirements_for_edit(proposal, depends_on_job_ids:, dependency_slugs:)
          job_ids = Array(depends_on_job_ids).filter_map { |id| Integer(id, exception: false) }
          slugs = Array(dependency_slugs).map(&:to_s)

          Array(proposal.dependency_requirements).select do |requirement|
            source = requirement.to_h
            job_id = Integer(source["job_id"] || source[:job_id] || source["depends_on_job_id"] || source[:depends_on_job_id], exception: false)
            proposal_slug = (source["proposal_slug"] || source[:proposal_slug] || source["depends_on"] || source[:depends_on] || source["slug"] || source[:slug]).to_s
            (job_id && job_ids.include?(job_id)) || (proposal_slug.present? && slugs.include?(proposal_slug))
          end
        end

        def route_to_backlog_update_value(proposal, attrs)
          unless backlog_routable_proposal?(proposal)
            raise ArgumentError, "Backlog routing is only available for standalone Job and Epic proposals."
          end

          ActiveModel::Type::Boolean.new.cast(attrs[:route_to_backlog])
        end

        def route_to_backlog_confirmation_value(proposal)
          unless backlog_routable_proposal?(proposal)
            raise ArgumentError, "Backlog routing is only available for standalone Job and Epic proposals."
          end

          ActiveModel::Type::Boolean.new.cast(params[:route_to_backlog])
        end

        def backlog_routable_proposal?(proposal)
          proposal.parent_proposal_id.nil? && (proposal.direct_job_proposal? || proposal.epic_bundle?)
        end

        def rebuild_proposal_dependencies!(chat_session, proposal, dependency_slugs)
          slugs = dependency_slugs.map(&:to_s).map(&:strip).reject(&:blank?).uniq
          dependencies = chat_session.proposals.where(slug: slugs).index_by(&:slug)
          missing = slugs - dependencies.keys
          raise ArgumentError, "Unknown proposal dependency: #{missing.first}" if missing.any?

          proposal.dependency_edges.destroy_all
          slugs.each do |slug|
            proposal.dependency_edges.create!(depends_on: dependencies.fetch(slug))
          end
        end

        def dependency_ids!(scope, raw_ids, name)
          ids = raw_ids.map(&:to_i).select(&:positive?).uniq
          found_ids = scope.where(id: ids).pluck(:id)
          missing = ids - found_ids
          raise ArgumentError, "Unknown #{name}: #{missing.first}" if missing.any?

          ids
        end

        def proposal_search_json(proposal)
          {
            id: proposal.id,
            slug: proposal.slug,
            title: proposal.title,
            state: proposal.state
          }
        end

        def proposal_action_payload(chat_session, proposal, system_message, message:)
          repository = chat_session.repository
          {
            message: message,
            proposal: ::App::ChatMessagePayload.proposal(proposal, chat_session: chat_session, repository: repository),
            messages: ::App::ChatMessagePayload.messages([ system_message ], repository: repository),
            pending_proposal_count: chat_session.proposals.where(state: "proposed").count
          }
        end

        def broadcast_proposal_updated(chat_session, proposal)
          repository = chat_session.repository
          payload = {
            action: "update_proposal",
            proposal_id: proposal.id,
            proposal: ::App::ChatMessagePayload.proposal(proposal, chat_session: chat_session, repository: repository),
            pending_proposal_count: chat_session.proposals.where(state: "proposed").count
          }
          if ::App::ChatMessagePayload.job_status_pending_proposal_kind?(proposal)
            payload[:job_status_proposal] = ::App::ChatMessagePayload.job_status_proposal_json(proposal)
          end
          event_args = {
            type: "updated",
            resource: "chat",
            id: chat_session.id,
            changed: [ "proposal" ],
            payload: payload
          }
          chat_session.app_event_readers.find_each do |p|
            AppEvents.broadcast(user: p, **event_args)
          end
        end

        def publish_goal_proposal_confirmed_event(proposal, result)
          goal = proposal.chat_goal
          return unless goal&.active?

          jobs = result.respond_to?(:jobs) ? Array(result.jobs) : []
          epics = if result.respond_to?(:epics)
            Array(result.epics)
          elsif result.respond_to?(:epic)
            Array(result.epic)
          else
            []
          end
          materialized = [
            *jobs.map { |job| "#{job.slug}:#{job.state}" },
            *epics.map { |epic| "#{epic.slug}:#{epic.state}" }
          ]
          ChatGoalWakeup.publish_work_event!(
            goal: goal,
            kind: "proposal_confirmed",
            subject: "Proposal confirmed",
            summary: "Proposal #{proposal.slug} was confirmed.",
            repository: proposal.effective_repository,
            proposal: proposal,
            work_state: {
              "proposal_id" => proposal.id,
              "proposal_slug" => proposal.slug,
              "state" => proposal.state,
              "materialized" => materialized
            },
            dedupe_key: "goal:#{goal.id}:proposal:#{proposal.id}:confirmed"
          )
        end

        def find_pending_action(chat_session)
          chat_session.pending_actions.find(params[:pending_action_id])
        end

        def coding_handoff_payload(job, chat_session)
          payload = { "job_id" => job.id }
          payload["branch_name"] = chat_session.coding_checkout_branch if job.pr_number.blank? && chat_session.coding_checkout_branch.present?
          payload
        end

        def find_pending_action_group(chat_session)
          chat_session.pending_action_groups.find(params[:pending_action_group_id])
        end

        def find_proposal(chat_session)
          chat_session.proposals.find(params[:proposal_id])
        end

        def validate_proposal_dependency_targets!(targets)
          targets.each { |target| ProposalDependencyValidator.validate!(target) }
        end

        def product_owner_proposal_adds_jobs_to_epics?(proposal)
          return false unless Current.user.product_owner?

          if proposal.epic_bundle?
            # A brand-new Epic (no target_epic) must include at least one child
            # Job to be confirmable at all -- ChatEpicProposalMaterializer
            # rejects zero-child Epics outright. Product owners are still
            # blocked from elaborating an EXISTING Epic with more Jobs (that's
            # the developer's job once they claim it); they are not blocked
            # from proposing an Epic's own required initial child Job(s).
            return false unless proposal.target_epic.present?

            return proposal.child_proposals.where(state: "proposed").exists?
          end

          ChatProposalFiler.ordered_closure([ proposal ]).any? do |candidate|
            candidate.proposed? &&
              candidate.target_epic_id.present? &&
              (candidate.syrus_issue? || candidate.job?)
          end
        end

        def chat_json(chat_session, counts: nil, turn_in_flight: nil, agent_busy: nil, turn_retry_state: nil)
          PerformanceLogging.phase("chat_json", chat_id: chat_session.id) do
            chat_session_json(
              chat_session,
              counts: counts,
              turn_in_flight: turn_in_flight,
              agent_busy: agent_busy,
              turn_retry_state: turn_retry_state
            )
          end
        end

        def chat_metadata_payload(chat_session, message: nil)
          PerformanceLogging.phase("chat_metadata_payload", chat_id: chat_session.id) do
            {
              message: message,
              chat: chat_metadata_json(chat_session)
            }
          end
        end

        def chat_metadata_json(chat_session)
          effective_provider = chat_session.effective_chat_provider

          {
            id: chat_session.id,
            title: chat_session.title,
            system_kind: chat_session.system_kind,
            pinned: chat_session.pinned?,
            pinned_context: chat_session.pinned_context,
            chat_provider: chat_session.chat_provider,
            effective_chat_provider: effective_provider,
            effective_chat_provider_label: chat_provider_label(effective_provider),
            chat_model: chat_session.chat_model,
            mode: chat_session.mode,
            chat_effort: chat_session.chat_effort,
            stop_requested_at: chat_session.stop_requested_at&.iso8601
          }
        end

        def chat_session_json(chat_session, counts: nil, turn_in_flight: nil, agent_busy: nil, turn_retry_state: nil)
          repository = PerformanceLogging.phase("chat_json.repository", chat_id: chat_session.id) { chat_session.repository }
          participants = chat_session.participants_payload
          effective_provider = PerformanceLogging.phase("chat_json.effective_provider", chat_id: chat_session.id) { chat_session.effective_chat_provider }
          counts ||= PerformanceLogging.phase("chat_json.counts", chat_id: chat_session.id) do
            chat_session_payload_counts(chat_session.id)
          end
          chat_image_count = PerformanceLogging.phase("chat_json.chat_image_count", chat_id: chat_session.id) do
            ChatMediaLibrary.chat_image_count(chat_session)
          end

          {
            id: chat_session.id,
            entity_revision: chat_session.entity_revision,
            current_user_id: Current.user.id,
            user_id: chat_session.user_id,
            read_only: chat_session.user_id != Current.user.id && participants.none? { |participant| participant.fetch(:id) == Current.user.id },
            title: chat_session.title.presence || ChatSession.fallback_title_for(repository),
            title_pending: chat_session.title_pending?,
            system_kind: chat_session.system_kind,
            conversation_kind: chat_session.conversation_kind,
            participants: participants,
            pinned: chat_session.pinned?,
            pinned_context: chat_session.pinned_context,
            chat_provider: chat_session.chat_provider,
            effective_chat_provider: effective_provider,
            effective_chat_provider_label: chat_provider_label(effective_provider),
            chat_model: chat_session.chat_model,
            mode: chat_session.mode,
            local_daemon_state: chat_session.local_daemon_state,
            local_daemon_repo: chat_session.local_daemon_repo,
            local_daemon_branch: chat_session.local_daemon_branch,
            chat_path: chat_path(chat_session),
            repository: repository ? { id: repository.id, slug: repository.slug, repository_path: repository_path(repository) } : nil,
            turn_in_flight: turn_in_flight.nil? ? chat_session.turn_in_flight? : turn_in_flight,
            agent_busy: agent_busy.nil? ? chat_session.agent_busy? : agent_busy,
            turn_retry_state: turn_retry_state.nil? ? ::App::ChatTurnRetryState.for(chat_session) : turn_retry_state,
            stop_requested_at: chat_session.stop_requested_at&.iso8601,
            last_message_at: chat_session.last_message_at&.iso8601,
            active_goal: PerformanceLogging.phase("chat_json.active_goal", chat_id: chat_session.id) { chat_goal_json(chat_session.active_goal) },
            suggested_next_step: chat_session.suggested_next_step,
            cumulative_input_tokens: chat_session.cumulative_input_tokens.to_i,
            cumulative_output_tokens: chat_session.cumulative_output_tokens.to_i,
            cumulative_cost_usd: chat_session.cumulative_cost.to_f,
            pending_proposal_count: counts.fetch(:proposed_proposals) + counts.fetch(:pending_actions),
            confirmed_proposal_count: counts.fetch(:confirmed_proposals),
            linked_direct_job_count: counts.fetch(:linked_direct_jobs),
            scratchpad_items_count: counts.fetch(:scratchpad_items),
            runtime_session_count: counts.fetch(:runtime_sessions),
            typed_artifact_count: PerformanceLogging.phase("chat_json.typed_artifact_count", chat_id: chat_session.id) { Array(chat_session.artifact("typed_artifacts")).size },
            chat_image_count: chat_image_count,
            has_chat_images: chat_image_count.positive?,
            coding_checkout_uncommitted: chat_session.coding_checkout_uncommitted?,
            coding_checkout_branch: chat_session.coding_checkout_branch,
            coding_relay_ready: chat_session.coding_relay_address.present? && chat_session.coding_relay_token.present?,
            chat_effort: chat_session.chat_effort
          }
        end

        def chat_session_payload_counts(chat_session_id)
          id = chat_session_id.to_i
          sql = <<~SQL.squish
            SELECT
              (SELECT COUNT(*) FROM chat_proposals WHERE chat_session_id = #{id} AND state = 'proposed') AS proposed_proposals,
              (SELECT COUNT(*) FROM chat_pending_actions WHERE chat_session_id = #{id} AND state = 'pending') AS pending_actions,
              (SELECT COUNT(*) FROM chat_proposals WHERE chat_session_id = #{id} AND state = 'confirmed') AS confirmed_proposals,
              (SELECT COUNT(*) FROM jobs WHERE linked_chat_id = #{id} AND kind = 'direct') AS linked_direct_jobs,
              (SELECT COUNT(*) FROM chat_scratchpad_items WHERE chat_session_id = #{id}) AS scratchpad_items,
              (SELECT COUNT(*) FROM runtime_sessions WHERE chat_session_id = #{id}) AS runtime_sessions
          SQL

          row = ActiveRecord::Base.connection.select_one(sql) || {}
          {
            proposed_proposals: row.fetch("proposed_proposals", 0).to_i,
            pending_actions: row.fetch("pending_actions", 0).to_i,
            confirmed_proposals: row.fetch("confirmed_proposals", 0).to_i,
            linked_direct_jobs: row.fetch("linked_direct_jobs", 0).to_i,
            scratchpad_items: row.fetch("scratchpad_items", 0).to_i,
            runtime_sessions: row.fetch("runtime_sessions", 0).to_i
          }
        end

        # Slim payload for the CHAT-<id> hover preview card. Deliberately
        # excludes everything chat_payload eagerly loads (transcript,
        # messages, bookmarks, scratchpad) — the hover card only needs
        # enough to render a title, participant avatars, and a
        # pending-work indicator.
        def chat_preview_json(chat_session)
          {
            id: chat_session.id,
            chat_slug: ::App::Presentation.chat_slug(chat_session),
            title: chat_session.title,
            title_pending: chat_session.title_pending?,
            participants: chat_session.participants_payload,
            pending_proposal_count: chat_session.proposals.pending.count,
            pending_actions_count: chat_session.pending_actions.pending.count
          }
        end

        def request_chat_process_kill!(chat_session, kinds:)
          SpawnedProcess.running
                        .where(kind: kinds)
                        .where("chat_session_id = :chat_id OR workdir = :workdir",
                               chat_id: chat_session.id,
                               workdir: chat_session.workspace_root.to_s)
                        .find_each { |process| process.request_kill!(user: Current.user) }
        end

        def retry_turn_error_status(result)
          result.code == :no_retry ? :unprocessable_content : :conflict
        end

        def repository_json(repository)
          {
            id: repository.id,
            slug: repository.slug
          }
        end

        def chat_repository_scope
          invocation_scoped_repository_scope(Repository.accessible_to(Current.user)).active.order(:owner, :name)
        end

        def update_chat_repository(chat_session, repository_id)
          if chat_session.messages.exists?
            render_error("validation_failed", t("api.chats.errors.repository_change_too_late"), status: :unprocessable_content)
            return
          end

          repository = repository_id.to_s.strip.presence ? chat_repository_scope.find(repository_id) : nil

          ChatSession.transaction do
            chat_session.repository_attachments.destroy_all
            chat_session.chat_attachments.create!(attachable: repository) if repository
          end

          render json: chat_mutation_payload(chat_session, message: "Chat repository updated.").deep_merge(chat: chat_metadata_json(chat_session.reload))
        end

        def available_chat_models_for(chat_session)
          ChatProviders.available_models(chat_session.effective_chat_provider)
        end
      end
    end
  end
end
