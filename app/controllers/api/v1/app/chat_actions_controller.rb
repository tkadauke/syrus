module Api
  module V1
    module App
      # Only the fixed routes below reach the inherited Chat workflows.
      class ChatActionsController < ChatsController
        include ChatActionGuard

        around_action :guard_action, except: %i[create options]

        def create
          return head :conflict if current_invocation_context || params[:account] != Current.user.id
          if params[:repository_id]
            repo = chat_repository_scope.find(params[:repository_id])
            return head :conflict unless repo.updated_at.iso8601(6) == params[:revision]
          end
          super
        end

        def options
          chat = find_chat_session
          return head :forbidden if current_invocation_context || chat.user_id != Current.user.id
          return head :conflict unless params[:account] == Current.user.id && Actions::Providers::Chat.revision(chat) == params[:revision]

          scope = chat_repository_scope.where.not(id: chat.attached_repositories.select(:id))
          repos = Actions::Providers::Chat.search_repositories(scope, params[:query].to_s.first(256)).limit(40)
          render json: {
            attach: repos.map { |repo| [ repo.id, repo.slug ] },
            detach: chat.attached_repositories.map { |repo| [ repo.id, repo.slug ] },
            switch_provider: chat_provider_options(chat).select { |option| option[:configured] && option[:value] != chat.effective_chat_provider }.map { |option| [ option[:value], option[:label] ] },
            cancel_wakeup: Actions::Providers::Chat.reminders(chat).map { |w| [ w.id, "#{w.fire_at.iso8601} #{w.prompt.truncate(120)}" ] }
          }
        end

        def pin = set_pin(true)
        def unpin = set_pin(false)

        def attach
          repository = chat_repository_scope.find(params.require(:repository_id))
          @action_chat.chat_attachments.create!(attachable: repository)
          head :no_content
        end

        def detach
          @action_chat.repository_attachments.find_by!(attachable_id: params.require(:repository_id)).destroy!
          head :no_content
        end

        def schedule
          fire_at = Time.iso8601(params.require(:fire_at).to_s)
          return head :unprocessable_content unless fire_at.future? && fire_at <= 1.year.from_now

          # A human-scheduled turn starts a new chain. ChatWakeup owns delivery.
          @action_chat.wakeups.create!(user: Current.user, prompt: required_text(:prompt), fire_at:, chain_depth: 1)
          head :no_content
        end

        def cancel_wakeup
          wakeup = @action_chat.wakeups.pending.where(user: Current.user).lock.find(params.require(:wakeup_id))
          return head :conflict if wakeup.metadata.present?

          wakeup.update!(state: "cancelled")
          head :no_content
        end

        def start_loop
          interval = Integer(params[:interval_seconds]) if params[:interval_seconds].present?
          ChatLoopCommand.new(chat_session: @action_chat, user: Current.user).start(prompt: required_text(:prompt), interval_seconds: interval)
          head :no_content
        end

        def pause_loop = transition_loop("pause")
        def resume_loop = transition_loop("resume")
        def stop_loop = transition_loop("stop")
        def detach_job = cancel_coding_checkout

        def create_coding_handoff
          job = attached_coding_job(@action_chat)
          return head :conflict unless job && job.id.to_s == params.require(:job_id).to_s
          super
        end

        def edit_goal
          params[:goal] = { prompt: required_text(:prompt), completion_condition: params[:completion_condition] }
          upsert_goal
        end

        def summarize
          params[:content] = I18n.t("api.chats.actions.summary", focus: required_text(:prompt))
          message
        end

        def proposal
          repository = @action_chat.repository
          return head :conflict unless repository.id.to_s == params.require(:repository_id).to_s

          proposal = @action_chat.proposals.create!(
            kind: "job", repository:, title: required_text(:title), body: required_text(:description),
            slug: "job-#{SecureRandom.hex(8)}", provider_setting: Job::ProviderSetting::Base::DEFAULT_VALUE,
            proposer: Current.user
          )
          @action_chat.messages.create!(role: "assistant", proposal:, content: { "text" => proposal.title })
          head :no_content
        end

        def fork
          ids = params.expect(message_ids: []).map { |id| Integer(id) }
          messages = @action_chat.active_messages.where(role: %w[user assistant], id: ids).order(:created_at, :id)
          return head :conflict unless ids.size.between?(1, 40) && messages.size == ids.size

          copy = Current.user.chat_sessions.create!(repository: @action_chat.repository, title: required_text(:title),
            chat_provider: @action_chat.chat_provider, last_message_at: Time.current)
          # Copy text only. A selected message cannot carry an executable card,
          # attachment reference or pending user turn into the new conversation.
          messages.each do |item|
            copy.messages.create!(role: item.role, content: { "text" => item.extract_text_from_content },
              sender_user_id: item.sender_user_id, skip_turn_trigger: true)
          end
          copy.pin_chat_provider!
          render json: { app_path: chat_path(copy) }, status: :created
        end

        def submit
          repository = @action_chat.repository
          branch = @action_chat.coding_checkout_branch
          return head :conflict unless params[:branch] == branch && repository.id.to_s == params[:repository_id].to_s

          stack = @action_chat.artifact("coding_handoff_stack")
          lineage = if stack.is_a?(Hash) && stack["repository_id"].to_i == repository.id
            stack.slice("lineage", "last_handoff_job_id", "last_base_sha", "last_head_sha", "last_handoff_branch", "last_source_branch")
          else
            { "lineage" => "fresh_main" }
          end
          @action_chat.pending_actions.create!(action: "submit_coding_changes", state: "pending", requested_by: "operator",
            payload: { repository_id: repository.id, branch:, title: required_text(:title), description: required_text(:description), stack: lineage })
          head :no_content
        end

        private

        def branch_chat_title(_source)
          required_text(:title)
        end

        def guard_action(&block)
          with_chat_action(action_name, params[:id], &block)
        rescue ArgumentError, ActiveRecord::RecordInvalid
          render_error("invalid_chat_action", I18n.t("api.chats.actions.invalid"), status: :unprocessable_content)
        end

        def required_text(key)
          value = params.require(key)
          raise ArgumentError unless value.is_a?(String) && value.present?
          value.strip
        end

        def set_pin(value)
          @action_chat.update!(pinned: value)
          head :no_content
        end

        def transition_loop(operation)
          ChatLoopCommand.new(chat_session: @action_chat, user: Current.user).call("/loop #{operation}")
          head :no_content
        end
      end
    end
  end
end
