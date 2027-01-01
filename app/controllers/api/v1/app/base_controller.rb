module Api
  module V1
    module App
      # JSON API for the browser SPA and app-scoped CLI calls. Browser
      # requests use session cookies; CLI requests may use bearer tokens.
      class BaseController < ApplicationController
        include Pundit::Authorization
        include JobEpicRefFinder
        include JsonApiVersioning
        include JsonErrorRendering
        include SecureFileDelivery

        TokenSession = Struct.new(:user, :invocation_context, keyword_init: true) do
          def destroy; end
        end

        skip_before_action :compute_system_alerts
        skip_forgery_protection if: :authenticated_bearer_token_request?
        around_action :audit_internal_cli_invocation
        # A mutating request saves a Job's Workflows, Steps and Runs many times;
        # send each Job's rollup broadcast once, when the request is done.
        around_action :coalesce_job_rollup_broadcasts, unless: -> { request.get? || request.head? }
        before_action :enforce_invocation_context_scope
        before_action :authorize_machine_invocation_context
        before_action :authorize_internal_cli_invocation
        before_action :prevent_shared_chat_mutations

        rescue_from ActiveRecord::RecordNotFound do |e|
          render_error("not_found", e.message, status: :not_found)
        end

        # The database still lists the attachment but storage has no file for
        # it (for example an upload lost in a storage outage). That is a
        # missing resource, not a server fault.
        rescue_from ActiveStorage::FileNotFoundError do
          raise if response.committed?

          render_error("file_missing", I18n.t("api.base.stored_file_missing"), status: :not_found)
        end

        rescue_from ActionController::ParameterMissing do |e|
          render_error("bad_request", e.message, status: :bad_request)
        end

        private

        def prevent_shared_chat_mutations
          return if request.get? || request.head?
          return unless Current.user
          return if read_only_chat_post?

          chat_id = params[:chat_id].presence
          chat_id ||= params[:id].presence if request.path.match?(%r{/chats/\d+})
          return unless chat_id

          chat = Current.user.accessible_chat_sessions.find_by(id: chat_id)
          return unless chat&.shared_with?(Current.user)
          return if chat.chat_participants.exists?(user_id: Current.user.id)

          render_error("forbidden", I18n.t("api.chats.errors.shared_read_only"), status: :forbidden)
        end

        # Minting an isolated preview-panel token changes no chat state, so
        # read-only viewers of a shared chat may use it. Every other POST
        # under /chats/:id stays forbidden for them.
        def read_only_chat_post?
          request.post? && request.path.match?(%r{\A/api/v1/app/chats/\d+/preview_panels/\d+/token\z})
        end

        def resume_session
          resume_api_token_session || super
        end

        def resume_api_token_session
          token_session = bearer_token_session
          return unless token_session

          Current.api_user = token_session.user unless token_session.invocation_context
          Current.session = token_session
        end

        def authenticated_bearer_token_request?
          bearer_token_session.present?
        end

        def bearer_token_session
          token = request.authorization.to_s[/\ABearer\s+(.+)\z/i, 1]
          return if token.blank?

          @bearer_token_session ||= begin
            if (user = User.authenticate_api_token(token))
              TokenSession.new(user: user)
            elsif (context = bearer_token_invocation_context(token))
              TokenSession.new(user: context.user, invocation_context: context)
            end
          end
        end

        def bearer_token_invocation_context(token)
          McpInvocationContext.resolve_for_app_api(token).tool_context
        rescue McpInvocationContext::InvalidContext
          nil
        end

        def request_authentication
          render_error("unauthorized", I18n.t("api.base.sign_in_required"), status: :unauthorized)
        end

        def reject_stale_job_revision?(job)
          expected = params[:expected_revision]
          return false if expected.blank? || expected.to_i == job.reload.entity_revision

          render_error("stale_job", I18n.t("api.base.stale_job"), status: :conflict)
          true
        end

        def policy_scope(scope, policy_scope_class: nil)
          restrict_invocation_relation(super)
        end

        def restrict_invocation_relation(relation)
          context = current_invocation_context
          return relation unless context && relation.respond_to?(:klass)

          case relation.klass.name
          when "Job"
            relation = relation.where(repository_id: context.allowed_repository_ids) if context.allowed_repository_ids.present?
            ids = context.invocation_allowed_job_ids
            relation = relation.where(id: ids) if ids
          when "Repository"
            relation = relation.where(id: context.allowed_repository_ids) if context.allowed_repository_ids.present?
          when "Epic"
            relation = relation.where(repository_id: context.allowed_repository_ids) if context.allowed_repository_ids.present?
          when "Workflow"
            relation = relation.joins(:job).where(jobs: { repository_id: context.allowed_repository_ids }) if context.allowed_repository_ids.present?
            ids = context.invocation_allowed_workflow_ids
            relation = relation.where(id: ids) if ids
          when "Run"
            relation = relation.joins(:job).where(jobs: { repository_id: context.allowed_repository_ids }) if context.allowed_repository_ids.present?
            ids = context.invocation_allowed_run_ids
            relation = relation.where(id: ids) if ids
          when "ChatSession"
            ids = context.invocation_allowed_chat_session_ids
            relation = relation.where(id: ids) if ids
          end

          relation
        end

        def invocation_scoped_chat_scope(scope)
          context = current_invocation_context
          return scope unless context
          return scope.none if context.run?

          scope.where(id: context.chat_session.id)
        end

        def invocation_scoped_repository_scope(scope)
          ids = Current.delegated_repository_ids
          ids ? scope.where(id: ids) : scope
        end

        def enforce_invocation_context_scope
          context = current_invocation_context
          return true unless context

          if controller_path.start_with?("api/v1/app/admin/") && !context.macos_worker?
            render_error(
              "forbidden",
              I18n.t("api.base.invocation_scope_forbidden"),
              status: :forbidden
            )
            return false
          end

          if disallowed_invocation_param?(context)
            status = params[:chat_id].present? ? :not_found : :forbidden
            render_error(
              "forbidden",
              I18n.t("api.base.invocation_scope_forbidden"),
              status:
            )
            return false
          end

          true
        end

        def authorize_internal_cli_invocation
          invocation = current_internal_cli_invocation
          return true unless invocation
          return true if invocation.allowed?

          render_error("forbidden", AppApi::InternalCliInvocation::DENIED_MESSAGE, status: :forbidden)
          false
        end

        def audit_internal_cli_invocation
          yield
        ensure
          current_internal_cli_invocation&.audit(status: response.status)
        end

        def current_internal_cli_invocation
          return @current_internal_cli_invocation if defined?(@current_internal_cli_invocation)

          context = current_invocation_context
          @current_internal_cli_invocation =
            context && (context.run? || context.chat?) ? AppApi::InternalCliInvocation.new(self, context: context) : nil
        end

        def current_invocation_context
          session = Current.session
          session.invocation_context if session.respond_to?(:invocation_context)
        end

        def disallowed_invocation_param?(context)
          invocation_param_id(:repository_id).then { |id| return true if id && context.allowed_repository_ids.present? && !context.allowed_repository_ids.include?(id) }
          invocation_param_id(:job_id).then { |id| return true if id && context.invocation_allowed_job_ids && !context.invocation_allowed_job_ids.include?(id) }
          invocation_param_id(:workflow_id).then { |id| return true if id && context.invocation_allowed_workflow_ids && !context.invocation_allowed_workflow_ids.include?(id) }
          invocation_param_id(:run_id).then { |id| return true if id && context.invocation_allowed_run_ids && !context.invocation_allowed_run_ids.include?(id) }
          invocation_param_id(:chat_id).then { |id| return true if id && context.invocation_allowed_chat_session_ids && !context.invocation_allowed_chat_session_ids.include?(id) }
          return true if context.chat? && params[:id].present? && controller_path.end_with?("/chats") && invocation_param_id(:id) != context.chat_session.id
          false
        end

        def authorize_machine_invocation_context
          context = current_invocation_context
          return true unless context&.macos_worker?
          return true if McpInvocationContext::MACOS_WORKER_UPDATE_PATHS.include?(request.path)

          render_error(
            "forbidden",
            I18n.t("api.base.machine_credential_forbidden"),
            status: :forbidden
          )
          false
        end

        def invocation_param_id(key)
          Integer(params[key], exception: false) if params[key].present?
        end

        def require_admin
          return if Current.user&.admin?

          render_error("forbidden", I18n.t("api.base.admin_forbidden"), status: :forbidden)
        end

        # Shared gate for execution/configuration mutations. Review, claim,
        # and administration endpoints use their narrower policy predicates.
        # Callers typically
        # find the job through the wider, repository-membership-based
        # JobPolicy::Scope first (so a visible-but-not-writable Job 403s
        # here instead of 404ing at the finder).
        def authorize_job_mutation!(job)
          return true if JobPolicy.new(Current.user, job).manage_execution?

          render_error("forbidden", I18n.t("api.base.job_mutation_forbidden"), status: :forbidden)
          false
        end

        def authorize_job_review!(job)
          return true if JobPolicy.new(Current.user, job).review?

          render_error("forbidden", I18n.t("api.base.job_mutation_forbidden"), status: :forbidden)
          false
        end

        def find_readable_job_by_ref(param = params[:job_id], includes: nil)
          scope = policy_scope(Job)
          scope = includes.is_a?(Array) ? scope.includes(*includes) : scope.includes(includes) if includes
          find_job_by_ref(scope, param)
        end

        def find_mutable_job_by_ref(param = params[:job_id], includes: nil)
          job = find_readable_job_by_ref(param, includes: includes)
          return job if authorize_job_mutation!(job)

          nil
        end

        # Same write-tier gate as JobPolicy#write?'s repository half, for
        # actions (like Coding Mode's `!` shell command execution) that act
        # directly on a repository checkout rather than an existing Job.
        def authorize_repository_write!(repository)
          return true if RepositoryPolicy.new(Current.user, repository).write?

          render_error("forbidden", I18n.t("api.base.repository_write_forbidden"), status: :forbidden)
          false
        end

        def readable_repository_scope
          invocation_scoped_repository_scope(Repository.accessible_to(Current.user))
        end

        def find_readable_repository(id = params[:repository_id])
          readable_repository_scope.find(id)
        end

        def find_writable_repository(id = params[:repository_id])
          repository = find_readable_repository(id)
          return repository if authorize_repository_write!(repository)

          nil
        end

        def writable_repository?(repository)
          RepositoryPolicy.new(Current.user, repository).write?
        end

        def authorize_repository_admin!(repository)
          return true if RepositoryPolicy.new(Current.user, repository).admin?

          render_error("forbidden", I18n.t("api.base.repository_admin_forbidden"), status: :forbidden)
          false
        end

        def plain_json(value)
          case value
          when ActionController::Parameters
            plain_json(value.to_unsafe_h)
          when Hash
            value.to_h.transform_values { |child| plain_json(child) }
          when Array
            value.map { |child| plain_json(child) }
          else
            value
          end
        end

        # Job rollups and chat headers are sent once per record when the
        # request ends, from its final state (see App::JobRollupBroadcasts and
        # App::ChatHeaderBroadcasts).
        def coalesce_job_rollup_broadcasts(&)
          ::App::JobRollupBroadcasts.coalescing { ::App::ChatHeaderBroadcasts.coalescing(&) }
        end
      end
    end
  end
end
