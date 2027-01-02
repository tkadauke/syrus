module Api
  module V1
    module App
      class CoworkersController < Syrus::Host::AppController
        include Syrus::Host::ChatProviderOptions
        include Syrus::Host::AgentProviderCatalogOptions

        around_action :validate_action_target, if: -> { params.key?(:action_account) || action_name == "action_check" }

        def action_check
          head :no_content
        end

        def index
          coworkers = scope.includes(avatar_attachment: :blob).order(Arel.sql("LOWER(name) ASC"), :id).to_a
          weekly_spend = Coworkers::Activity.weekly_spend_by_coworker(
            coworkers: coworkers, user: Syrus::Host::Current.user
          )
          render json: {
            coworkers: coworkers.map { |coworker| summary_json(coworker, weekly_spend_usd: weekly_spend.fetch(coworker.id)) },
            syrus: syrus_json,
            provisioning_attempts: Coworkers::ProvisioningAttempt.where(owner_user: Syrus::Host::Current.user)
              .unresolved.order(updated_at: :desc).limit(25).map(&:public_status)
          }
        end

        def options
          render json: {
            accent_hexes: scope.pluck(:accent_hex),
            model_options: model_options_json,
            grant_catalog: grant_catalog_json
          }
        end

        def show
          coworker = find_coworker
          render json: { coworker: base_detail_json(coworker) }
        end

        def chats
          coworker = authorized_coworker
          render json: { chats: chats_json(coworker), available_chats: available_chats_json(coworker) }
        end

        def conversation_index
          coworker = authorized_coworker
          render json: Coworkers::ConversationIndex.new(
            coworker: coworker, user: Syrus::Host::Current.user, filter: params[:q], sort: params[:sort], cursor: params[:cursor]
          ).call
        rescue Coworkers::ConversationIndex::InvalidCursor => error
          render_error("invalid_cursor", error.message, status: :bad_request)
        end

        def capabilities
          coworker = authorized_coworker
          render json: {
            grants: coworker.permission_rules.entries.reject { |entry| entry[:approval_policy] == "off" },
            grant_catalog: grant_catalog_json,
            job_autonomy_comparison: Coworkers::JobAutonomyComparison.call(coworker:)
          }
        end

        def autonomy
          coworker = authorized_coworker
          render json: Coworkers::AutonomyInbox.new(coworker:, user: Syrus::Host::Current.user).call
        end

        def disable_autonomy
          coworker = find_coworker
          authorize coworker, :manage_grants?, policy_class: CoworkerPolicy
          revoked = Coworkers::AutonomyKillSwitch.call(coworker:, actor: Syrus::Host::Current.user)
          render json: { revoked: }
        end

        def schedules
          coworker = authorized_coworker
          render json: { schedules: schedules_json(coworker) }
        end

        def environment
          coworker = environment_coworker
          record = coworker.environment
          render json: {
            environment: record && Coworkers::EnvironmentPageSerializer.new(
              record, coworker:, administrator: Syrus::Host::Current.user.admin?
            ).as_json,
            feature_enabled: Feature.coworker_custom_environments_enabled?,
            source: {
              repository: coworker.workspace_repo,
              branch: "coworkers/#{coworker.handle}",
              path: "environment/"
            }
          }
        end

        def environment_action
          return head :forbidden unless Syrus::Host::Current.user.admin?

          coworker = environment_coworker
          environment = coworker.environment || raise(ActiveRecord::RecordNotFound)
          action_key = params.require(:action_key).to_s
          unless PendingActions::CoworkerEnvironmentAction.supports_action?(action_key)
            raise ArgumentError, "unsupported coworker environment action"
          end
          invocation = Syrus::Host::PendingActionApiInvocation.new(
            action_key:, reason: params[:reason], user: Syrus::Host::Current.user,
            payload: params.fetch(:payload, {}).permit!.to_h.merge("environment_id" => environment.id)
          )
          invocation.call
          render json: { ok: true, message: I18n.t("api.coworkers.environment_action_completed") }
        rescue ActiveRecord::RecordInvalid, ArgumentError => error
          render_error("invalid_environment_action", error.message, status: :unprocessable_content)
        end

        def review_context
          coworker = authorized_review_coworker
          return unless coworker
          context = Coworkers::ReviewContext.find_by!(coworker:, run_id: params[:run_id])
          Syrus::Host::AdminActions.log!(user: Syrus::Host::Current.user, action: "coworker_review_context_read",
            params: { "coworker_id" => coworker.id, "run_id" => context.run_id })
          render json: { run_id: context.run_id, manifest: context.manifest, exact_context: context.exact_context,
                         persistence_state: context.persistence_state, tombstoned_at: context.tombstoned_at }
        end

        def review_journal
          coworker = authorized_review_coworker
          return unless coworker
          context = Coworkers::ReviewContext.find_by!(coworker:, run_id: params[:run_id])
          repository = coworker.workspace_repository or raise ActiveRecord::RecordNotFound
          reader = Syrus::Host::RepositoryContent.for(repository, user: Syrus::Host::Current.user)
          revision = reader.resolve("coworkers/#{coworker.handle}")
          path = "reviews/journal/evidence-#{context.review_evidence_id}.md"
          journal = reader.read(revision, path, max_bytes: 64.kilobytes)
          Syrus::Host::AdminActions.log!(user: Syrus::Host::Current.user, action: "coworker_review_journal_read",
            params: { "coworker_id" => coworker.id, "run_id" => context.run_id, "review_evidence_id" => context.review_evidence_id })
          render json: { run_id: context.run_id, review_evidence_id: context.review_evidence_id, path:, content: journal.text,
                         truncated: journal.truncated, persisted_commit_sha: context.persisted_commit_sha }
        end

        def create
          coworker = Coworkers::Coworker.new(owner_user: Syrus::Host::Current.user)
          authorize coworker, :create?, policy_class: CoworkerPolicy
          created = Coworkers::Create.call(owner: Syrus::Host::Current.user, idempotency_key: request.headers["Idempotency-Key"] || params[:idempotency_key],
            **create_params.to_h.symbolize_keys, avatar: params[:avatar], grants: requested_grants)
          render json: { coworker: detail_json(created), redirect_to: "/coworkers/#{created.id}" }, status: :created
        rescue ActiveRecord::RecordInvalid => error
          render_error("validation_failed", error.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        rescue Coworkers::Create::InvalidRemote, Coworkers::Create::BranchExists, ArgumentError => error
          render_error("validation_failed", error.message, status: :unprocessable_content)
        rescue Coworkers::Create::CreationFailed => error
          render_error(error.outcome.to_s, error.message, status: error.outcome == :cleanup_pending ? :accepted : :unprocessable_content)
        end

        def retry_provisioning_cleanup
          attempt = provisioning_attempt
          Coworkers::ProvisioningCleanupJob.perform_later(attempt.id)
          render json: { provisioning_attempt: attempt.public_status }, status: :accepted
        end

        def acknowledge_provisioning_cleanup
          attempt = provisioning_attempt
          unless attempt.state == "manual_attention"
            return render_error("invalid_state", "only manual-attention cleanup can be acknowledged", status: :unprocessable_content)
          end
          attempt.update!(acknowledged_at: Time.current, acknowledged_by: Syrus::Host::Current.user)
          render json: { provisioning_attempt: attempt.public_status }
        end

        def update
          coworker = find_coworker
          authorize coworker, :update?, policy_class: CoworkerPolicy
          Coworkers::BranchLifecycle.new(coworker).rename!(handle: params.require(:handle))
          attributes = update_params.except(:handle, :about)
          attributes[:role_summary] = update_params[:about] if update_params.key?(:about)
          coworker.update!(attributes)
          render json: { coworker: base_detail_json(coworker) }
        rescue Coworkers::OperationLock::Busy => error
          render_error("coworker_busy", error.message, status: :conflict)
        rescue ActiveRecord::RecordInvalid, ArgumentError => error
          render_error("validation_failed", error.message, status: :unprocessable_content)
        end

        def destroy
          coworker = find_coworker
          authorize coworker, :destroy?, policy_class: CoworkerPolicy
          Coworkers::BranchLifecycle.new(coworker).archive!
          render json: { coworker: base_detail_json(coworker.reload) }
        rescue Coworkers::OperationLock::Busy => error
          render json: { error: { code: "coworker_busy", message: error.message, blockers: error.blockers } }, status: :conflict
        end

        def restore
          coworker = find_coworker
          authorize coworker, :update?, policy_class: CoworkerPolicy
          Coworkers::BranchLifecycle.new(coworker).restore!
          render json: { coworker: base_detail_json(coworker.reload) }
        rescue ArgumentError => error
          render_error("invalid_state", error.message, status: :unprocessable_content)
        end

        def update_grant
          coworker = find_coworker
          authorize coworker, :manage_grants?, policy_class: CoworkerPolicy
          Coworkers::GrantUpdate.call(
            owner: Syrus::Host::Current.user, coworker: coworker, capability: params[:capability],
            approval_policy: params.require(:approval_policy), constraints: grant_constraints, **grant_scope_argument,
            confirmed: params[:confirmed]
          )
          head :no_content
        rescue Coworkers::GrantUpdate::ConfirmationRequired => error
          render_error("confirmation_required", error.message, status: :conflict)
        rescue ActiveRecord::RecordInvalid, ArgumentError, KeyError => error
          render_error("validation_failed", error.message, status: :unprocessable_content)
        end

        def create_chat
          coworker = find_coworker
          authorize coworker, :manage_chats?, policy_class: CoworkerPolicy
          chat = Coworkers::CreateSideChat.call(coworker:, user: Syrus::Host::Current.user, repository: workspace_repository(coworker))
          render json: { chat_path: "/chats/#{chat.id}" }, status: :created
        end

        def add_to_chat
          chat = owned_chat
          coworker = find_coworker
          entry = Coworkers::ChatAgent.create_or_find_by!(chat_session: chat, coworker: coworker) do |agent|
            agent.added_by_user = Syrus::Host::Current.user
          end
          render json: { agent: roster_json(entry) }, status: :created
        rescue ActiveRecord::RecordInvalid => error
          render_error("validation_failed", error.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def remove_from_chat
          entry = Coworkers::ChatAgent.find_by!(chat_session: owned_chat, coworker: find_coworker)
          entry.destroy!
          head :no_content
        end

        def update_chat_agent
          entry = Coworkers::ChatAgent.find_by!(chat_session: owned_chat, coworker: find_coworker)
          entry.update!(after_reply: params.require(:after_reply))
          render json: { agent: roster_json(entry) }
        rescue ActiveRecord::RecordInvalid => error
          render_error("validation_failed", error.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        end

        def workspace
          coworker = find_coworker
          authorize coworker, :show?, policy_class: CoworkerPolicy
          payload = Coworkers::WorkspaceBrowser.new(
            coworker: coworker, repository: workspace_repository(coworker), user: Syrus::Host::Current.user
          ).call(path: params[:path], filters: params.permit(:search, :extension, :folder, :path_prefix, :filename,
            :filename_exact, :area, :content_kind, :min_size, :max_size, :modified_after, :modified_before, :sort, :cursor).to_h.symbolize_keys)
          render json: payload
        rescue Coworkers::WorkspaceBrowser::InvalidCursor => error
          render_error("invalid_cursor", error.message, status: :bad_request)
        rescue ActiveRecord::RecordNotFound, Syrus::Host::RepositoryContent::Unavailable, Syrus::Host::RepositoryContent::UnknownRevision => error
          Rails.logger.info("[Coworkers::WorkspaceBrowser] workspace unavailable: #{error.class}: #{error.message}")
          render_error("remote_unavailable", I18n.t("api.coworkers.memory_unavailable"), status: :service_unavailable)
        end

        def retry_workspace_save
          coworker = find_coworker
          authorize coworker, :show?, policy_class: CoworkerPolicy
          link = coworker.coworker_chats.find(params.require(:chat_id))
          return render_error("workspace_already_saved", I18n.t("api.coworkers.workspace_already_saved"), status: :unprocessable_content) unless link.unsaved_workspace?
          Coworkers::UnsavedWorkspace.new(link.chat_session).schedule_manual_retry!
          render json: { unsaved_workspace: link.reload.unsaved_workspace_json }, status: :accepted
        end

        def activity
          coworker = find_coworker
          authorize coworker, :show?, policy_class: CoworkerPolicy
          render json: Coworkers::Activity.new(
            coworker: coworker, user: Syrus::Host::Current.user,
            jobs_cursor: params[:jobs_cursor], side_chats_cursor: params[:side_chats_cursor],
            filters: params.permit(:state, :created_after, :created_before, :source, :failures_only, :query).to_h.symbolize_keys
          ).call.merge(message_traffic: message_traffic_json(coworker))
        rescue Coworkers::Activity::InvalidCursor => error
          render_error("invalid_cursor", error.message, status: :bad_request)
        end

        def approvals
          coworker = find_coworker
          authorize coworker, :show?, policy_class: CoworkerPolicy
          render json: { approvals: Coworkers::PendingApprovals.new(owner: Syrus::Host::Current.user, coworker: coworker).relation.map { |action| approval_json(action, coworker:) } }
        end

        def approve
          action = find_approval
          if action.enqueue_confirmation!(user: Syrus::Host::Current.user)
            render json: { approval: approval_json(action.reload, coworker: find_coworker) }, status: :accepted
          else
            render_error("approval_inactive", I18n.t("api.coworkers.approval_inactive"), status: :unprocessable_content)
          end
        rescue ActiveRecord::RecordInvalid, ArgumentError => error
          render_error("approval_expired", error.message, status: :unprocessable_content)
        end

        def reject
          action = find_approval
          if action.reject!(user: Syrus::Host::Current.user)
            render json: { approval: approval_json(action.reload, coworker: find_coworker) }
          else
            render_error("approval_inactive", I18n.t("api.coworkers.approval_inactive"), status: :unprocessable_content)
          end
        end

        def create_schedule
          coworker = find_coworker
          authorize coworker, :update?, policy_class: CoworkerPolicy
          repository = workspace_repository(coworker)
          return unless authorize_repository_write!(repository)

          task = coworker.schedules.new(
            schedule_params.merge(
              user: Syrus::Host::Current.user, repository: repository,
              pr_pileup_policy: "skip", auto_approve_mode: "never",
              after_run: schedule_params[:after_run].presence || "wake"
            )
          )
          if task.save
            render json: { schedule: schedule_json(task) }, status: :created
          else
            render_error("validation_failed", task.errors.full_messages.to_sentence, status: :unprocessable_content)
          end
        end

        def pause_schedule
          task = find_schedule
          return unless task
          return render_error("not_pausable", "Only an enabled task can be paused.", status: :unprocessable_content) unless task.active?

          task.pause!(reason: "operator")
          render json: { schedule: schedule_json(task.reload) }
        end

        def update_schedule
          task = find_schedule
          return unless task

          permitted = task.system_schedule? ? params.expect(schedule: %i[schedule_input]) : schedule_params
          if task.update(permitted)
            render json: { schedule: schedule_json(task.reload) }
          else
            render_error("validation_failed", task.errors.full_messages.to_sentence, status: :unprocessable_content)
          end
        end

        def resume_schedule
          task = find_schedule
          return unless task
          return render_error("not_resumable", "A fired one-shot task cannot be resumed.", status: :unprocessable_content) if task.fired?

          task.resume!
          render json: { schedule: schedule_json(task.reload) }
        end

        def fire_schedule
          task = find_schedule
          return unless task

          revision = params[:action_revision] if params.key?(:action_account)
          result = Coworkers::ScheduledTaskFireHandler::Confirmation.set(revision:) do
            ScheduledTasks::Fire.new(task).call
          end
          render json: { schedule: schedule_json(task.reload), fired: result.fired?, reason: result.reason, job_id: result.job&.id }
        end
        def test_remote
          match = params.require(:workspace_repo).to_s.strip.match(%r{\A(?:https://github\.com/|git@github\.com:)([^/]+)/([^/]+?)(?:\.git)?/?\z}i)
          return render_error("validation_failed", I18n.t("api.coworkers.invalid_workspace_remote"), status: :unprocessable_content) unless match

          Coworkers::RemoteWorkspace.new(owner: match[1], name: match[2], user: Syrus::Host::Current.user).test_push_access!
          render json: { message: I18n.t("api.coworkers.push_access_verified") }
        rescue StandardError => error
          render_error("remote_unavailable", error.message, status: :unprocessable_content)
        end

        def sidebar_badge
          render json: { count: Coworkers::PendingApprovals.new(owner: Syrus::Host::Current.user).count }
        end

        private

        # The route still selects the operation. The palette only supplies an
        # additional precondition, including for submissions from a handoff.
        def validate_action_target
          actor = Syrus::Host::Current.user
          key = action_name == "action_check" ? params[:command] : action_name
          raise Syrus::Host::Actions::Stale if current_invocation_context || !Coworkers.enabled? ||
            actor.reload.id.to_s != params[:action_account].to_s || key != params[:command]

          return yield if key == "create"
          if %w[destroy restore create_chat create_schedule].include?(action_name)
            return with_profile_target(key, actor) { yield }
          end

          # Provisioning, remote checks and environment work have their own
          # transaction boundaries. Do not hold row locks across remote calls.
          if %w[action_check update test_remote environment_action fire_schedule].include?(action_name)
            check_choice!(actor, key, lock: false)
            yield
          else
            Coworkers::Coworker.transaction do
              check_choice!(actor, key, lock: true)
              yield
            end
          end
        rescue Syrus::Host::Actions::Stale
          render_error("stale_action", I18n.t("api.coworkers.stale_action"), status: :conflict)
        end

        def with_profile_target(key, actor)
          target = { type: params[:action_type], id: params[:action_target], revision: params[:action_revision] }
          Syrus::Host::Actions.with_targets!(
            provider: Coworkers::Actions, command: "coworkers.controls.#{key}", account: actor.id,
            type: Coworkers::Actions::TYPE, targets: [ target ],
            scope: ->(user) { Coworkers::Actions.new(user, params[:id]).scope },
            eligible: ->(user, record) {
              choice = Coworkers::Actions.new(user, record.id).choices(key, "", 1).first
              choice && !choice[:disabled]
            },
            revision: ->(record) { Coworkers::Actions.revision(record) }
          ) do |_user, records|
            yield
            raise ActiveRecord::Rollback unless response.successful?

            # Child creation consumes the reviewed parent revision as well.
            records.first.touch if %w[create_chat create_schedule].include?(key)
          end
        end

        def check_choice!(actor, key, lock:)
          identity = params[:action_target].to_s
          raise Syrus::Host::Actions::Stale unless identity.match?(/\A[1-9]\d{0,18}(?::[1-9]\d{0,18})?\z/)

          parent, child = identity.split(":")
          cleanup = Coworkers::Actions::CLEANUP.key?(key)
          catalog = Coworkers::Actions.new(actor, cleanup ? nil : parent)
          if lock && !cleanup
            raise Syrus::Host::Actions::Stale unless catalog.scope.lock.first
          end
          row = catalog.choices(key, "", 1, child: cleanup ? parent : child, lock:).first
          raise Syrus::Host::Actions::Stale unless row && !row[:disabled] && row[:id] == identity &&
            row[:revision] == params[:action_revision] && row[:type] == params[:action_type]
          return if action_name == "action_check"

          if cleanup
            raise Syrus::Host::Actions::Stale unless params[:attempt_id].to_s == parent
          elsif key == "test_remote"
            params[:workspace_repo] = catalog.scope.first!.workspace_repo
          else
            raise Syrus::Host::Actions::Stale unless params[:id].to_s == parent
            expected = params.values_at(:schedule_id, :approval_id, :chat_id).compact.map(&:to_s)
            raise Syrus::Host::Actions::Stale unless expected == Array(child)
            params[:after_reply] = row[:after_reply] if key == "update_chat_agent"
          end
        end

        def environment_coworker
          return Coworkers::Coworker.includes(coworker_chats: :chat_session).find(params[:id]) if Syrus::Host::Current.user.admin?

          authorized_coworker
        end

        def authorized_review_coworker
          coworker = Coworkers::Coworker.find(params[:id])
          return coworker if Syrus::Host::Current.user.admin? || coworker.owner_user_id == Syrus::Host::Current.user.id

          head :forbidden
          nil
        end

        def provisioning_attempt
          Coworkers::ProvisioningAttempt.where(owner_user: Syrus::Host::Current.user).find(params[:attempt_id])
        end

        def scope = CoworkerPolicy::Scope.new(Syrus::Host::Current.user, Coworkers::Coworker.all).resolve

        def find_coworker = scope.includes(coworker_chats: :chat_session).find(params[:id])

        def authorized_coworker
          find_coworker.tap { |coworker| authorize coworker, :show?, policy_class: CoworkerPolicy }
        end

        def owned_chat
          Syrus::Host::ChatSessions.active.find_by!(id: params[:chat_id], user_id: Syrus::Host::Current.user.id)
        end

        def find_approval
          coworker = find_coworker
          authorize coworker, :show?, policy_class: CoworkerPolicy
          Coworkers::PendingApprovals.new(owner: Syrus::Host::Current.user, coworker: coworker).relation.find(params[:approval_id])
        end

        def approval_json(action, coworker:)
          {
            id: action.id, tool_name: action.payload["tool_name"], tool_input: action.payload["arguments"],
            run_id: action.payload["run_id"], chat_id: action.chat_session_id,
            created_at: action.created_at.iso8601, state: action.state,
            actor: {
              name: coworker.name, handle: coworker.handle, avatar_key: coworker.avatar_key,
              avatar_url: coworker.avatar_url, accent_hex: coworker.accent_hex
            }
          }
        end

        def roster_json(entry)
          coworker = entry.coworker
          { id: coworker.id, name: coworker.name, handle: coworker.handle, accent_hex: coworker.accent_hex,
            avatar_key: coworker.avatar_key, avatar_url: coworker.avatar_url, removable: true,
            after_reply: entry.after_reply }
        end

        def create_params
          params.permit(:name, :handle, :workspace_repo, :about, :accent_hex, :avatar_key, :chat_provider, :chat_model, :chat_effort)
        end

        def update_params
          params.permit(:name, :handle, :about, :accent_hex, :avatar_key, :chat_provider, :chat_model)
        end

        def grant_constraints
          params.permit(constraints: [ :max_spawns_per_run, :max_spawns_per_day, :max_open_jobs,
            :max_self_approvals_per_day, :max_feedback_rounds_per_job, :allow_sensitive_changes, :mode,
            { confirm_paths: [] } ])[:constraints]&.to_h || {}
        end

        def grant_scope_argument
          params.key?(:scope) ? { scope: params[:scope] } : {}
        end

        def requested_grants
          return unless params.key?(:grants)
          scopes = params[:grant_scopes].respond_to?(:to_unsafe_h) ? params[:grant_scopes].to_unsafe_h : params[:grant_scopes].to_h
          Array(params[:grants]).map do |raw|
            if raw.respond_to?(:to_unsafe_h) || raw.respond_to?(:to_h)
              attributes = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
              { capability: attributes["capability"] || attributes[:capability], scope: attributes["scope"] || attributes[:scope] }
            else
              raw_scope = scopes[raw.to_s]
              { capability: raw, scope: raw_scope.present? ? JSON.parse(raw_scope) : nil }
            end
          end
        rescue JSON::ParserError
          raise ArgumentError, "invalid grant scope"
        end

        def grant_catalog_json
          defaults = Coworkers::Create::DEFAULT_GRANTS.keys.to_set
          Coworkers::GrantCatalog.all.map { |descriptor| descriptor.as_json(user: Syrus::Host::Current.user).merge(default_enabled: defaults.include?(descriptor.name)) }
        end

        def summary_json(coworker, weekly_spend_usd: nil)
          weekly_spend_usd ||= Coworkers::Activity.new(coworker: coworker, user: Syrus::Host::Current.user).week_spend
          {
            id: coworker.id, name: coworker.name, handle: coworker.handle, role_summary: coworker.role_summary,
            action_revision: Coworkers::Actions.revision(coworker), state: coworker.state, accent_hex: coworker.accent_hex, avatar_key: coworker.avatar_key,
            avatar_url: coworker.avatar_url, path: "/coworkers/#{coworker.id}",
            weekly_spend_usd: weekly_spend_usd
          }
        end

        def base_detail_json(coworker)
          summary_json(coworker).merge(
            chat_provider: coworker.chat_provider, chat_model: coworker.chat_model,
            effective_model: coworker.chat_model,
            workspace_repo: coworker.workspace_repo, about: coworker.role_summary
          )
        end

        def detail_json(coworker)
          base_detail_json(coworker).merge(chats: chats_json(coworker),
            available_chats: available_chats_json(coworker),
            grants: coworker.permission_rules.entries.reject { |entry| entry[:approval_policy] == "off" },
            grant_catalog: grant_catalog_json,
            schedules: schedules_json(coworker),
            message_traffic: message_traffic_json(coworker))
        end

        def chats_json(coworker)
          coworker.listed_chats.reject { |link| link.chat_session.deleted? }.sort_by { |link| [ link.main? ? 0 : 1, link.id ] }.map do |link|
            { id: link.chat_session_id, link_id: link.id, role: link.role, title: link.chat_session.title,
              path: "/chats/#{link.chat_session_id}", unsaved_workspace: link.unsaved_workspace_json }
          end
        end

        def schedules_json(coworker)
          tasks = coworker.schedules.alive.order(:created_at).to_a
          results = Coworkers::ScheduleLatestResults.new(tasks:, user: Syrus::Host::Current.user).call
          tasks.map { |task| schedule_json(task, latest_result: results.fetch(task)) }
        end

        def schedule_json(task, latest_result: nil)
          latest_result ||= Coworkers::ScheduleLatestResults.new(tasks: [ task ], user: Syrus::Host::Current.user).call.fetch(task)
          journaling_overdue = task.system_key == Coworkers::SystemSchedules::JOURNALING &&
            Coworkers::Prompts::Journaling.new.attention_required?(task:, now: Time.current)
          {
            id: task.id, name: task.name, prompt: task.prompt, kind: task.kind, state: task.state,
            system_key: task.system_key, last_journaled_on: task.last_journaled_on&.iso8601,
            last_system_result: task.last_system_result, last_system_result_reason: task.last_system_result_reason,
            journaling_overdue: journaling_overdue,
            latest_result: latest_result,
            after_run: task.after_run,
            schedule_input: task.schedule_input, schedule_explanation: task.schedule_explanation,
            fire_at: task.fire_at&.iso8601, next_fire_at: task.next_fire_at&.iso8601,
            last_fired_at: task.last_fired_at&.iso8601
          }
        end

        def schedule_params
          params.expect(schedule: %i[name prompt kind schedule_input cron_expression fire_at after_run])
        end

        def find_schedule
          coworker = find_coworker
          authorize coworker, :update?, policy_class: CoworkerPolicy
          task = coworker.schedules.alive.find(params[:schedule_id])
          return task if authorize_repository_write!(task.repository)

          nil
        end

        def message_traffic_json(coworker)
          main_chat = coworker.coworker_chats.find(&:main?)&.chat_session
          messages = main_chat ? main_chat.messages.active.where("created_at >= ?", 30.days.ago) : Syrus::Host::ChatMessages.none
          status_sql = "content ->> '$.coworker_message.status'"
          delivered = messages.where("(#{status_sql} IS NULL OR #{status_sql} IN ('', 'null'))")
          sent = delivered.where("content ->> '$.coworker_message.direction' = ?", "outgoing").count
          received = delivered.where("content ->> '$.coworker_message.direction' = ?", "incoming").count
          events = messages.where("#{status_sql} IN (?)", %w[refused rate_limited])
            .order(created_at: :desc, id: :desc).limit(20).filter_map do |message|
            entry = message.content["coworker_message"] if message.content.is_a?(Hash)
            next unless entry

            { status: entry.fetch("status"), receiver_handle: entry.fetch("receiver_handle"),
              reason: message.extract_text_from_content, occurred_at: message.created_at.iso8601 }
          end
          { sent: sent, received: received, window_days: 30, delivery_events: events }
        end

        def available_chats_json(coworker)
          chats = Syrus::Host::Current.user.chat_sessions.active.order(last_message_at: :desc, id: :desc).limit(100).to_a
          chat_ids = chats.map(&:id)
          rostered_ids = Coworkers::ChatAgent.where(coworker: coworker, chat_session_id: chat_ids).pluck(:chat_session_id).to_set
          own_chat_ids = Coworkers::Chat.where(coworker: coworker, chat_session_id: chat_ids).pluck(:chat_session_id).to_set

          chats.map do |chat|
            {
              id: chat.id, title: chat.title.presence || "Chat ##{chat.id}",
              rostered: rostered_ids.include?(chat.id), implicit: own_chat_ids.include?(chat.id)
            }
          end
        end

        def workspace_repository(coworker)
          match = coworker.workspace_repo.match(%r{github\.com[:/]([^/]+)/([^/]+?)(?:\.git)?\z}i)
          raise ActiveRecord::RecordNotFound unless match

          Syrus::Host::Repositories.where("LOWER(owner) = ? AND LOWER(name) = ?", match[1].downcase, match[2].downcase).first!
        end

        def syrus_json
          { name: "Syrus", handle: "syrus", role_summary: "Engineer", state: "active", accent_hex: "#FBCFD3", avatar_key: nil, avatar_url: nil, built_in: true }
        end

        def model_options_json
          agent_provider_catalog_options(Syrus::Host::Current.user).fetch(:agent_providers).filter_map do |provider|
            next unless provider.fetch(:configured)

            {
              provider: provider.fetch(:value),
              provider_label: provider.fetch(:label),
              models: provider.fetch(:models)
            }
          end
        end
      end
    end
  end
end
