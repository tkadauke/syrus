module Api
  module V1
    module App
      class JobCollaborationController < BaseController
        Provider = ::Actions::Providers::JobCollaboration
        Stale = Syrus::Host::Actions::Stale
        PLANNING = %w[assignEpic removeEpic track addDependency addEpicDependency replace].freeze

        before_action :check_context
        rescue_from Stale, ActiveRecord::RecordNotUnique do
          render_error("stale_job", I18n.t("api.base.stale_job"), status: :conflict)
        end

        def options
          job = @owner.scope.find(params[:job_id])
          raise Stale unless @owner.target(job) == @target && eligible?(job)

          render json: { slug: job.slug, title: job.issue_title }.merge(::Actions::JobOptions.new(Current.user, job, @owner).for(@key, params[:query].to_s.first(256)))
        end

        def planning
          raise Stale unless PLANNING.include?(@key)

          job = @owner.scope.find(params[:job_id])
          raise Stale unless @owner.target(job) == @target && eligible?(job)
          raise Stale unless params[:value].is_a?(String)

          Job.transaction do
            epic_ids = [ job.epic_id ].compact
            if %w[assignEpic removeEpic addEpicDependency].include?(@key)
              epic_ids << Epic.accessible_to(Current.user).find(params[:value]).id
            end
            Epic.where(id: epic_ids).order(:id).lock.load if epic_ids.any?
            if %w[replace addDependency].include?(@key)
              @owner.scope.where(id: [ job.id, params[:value] ]).reorder(:id).lock.load
            end
            Syrus::Host::Actions.with_targets!(
              provider: Provider, command: "core.#{Provider::KEY}.#{@key}", account: params[:account],
              targets: [ @target ], type: "job", scope: ->(user) { Job.visible_to(user) },
              eligible: ->(_user, job) { eligible?(job) }, revision: ->(job) { job.entity_revision.to_s }
            ) do |user, jobs|
              job = jobs.fetch(0)
              ::Actions::JobPlanning.new(user, job, @owner).apply!(@key, params[:value], params[:remove])
            end
          end
          AppEvents.broadcast(user: Current.user, type: "updated", resource: "job", id: @target[:id].to_i, changed: [ "dependencies", "epic", "delivery_track" ])
          render json: { id: @target[:id] }
        rescue ActiveRecord::RecordInvalid, JobDependencyEditGuard::ActiveRunRejection => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        end

        private

        def check_context
          response.headers["Cache-Control"] = "private, no-store"
          return head :forbidden if current_invocation_context

          @target = ::Actions::Catalog.identity(request.request_parameters["target"])
          raise Stale unless @target && @target[:id] == params[:job_id] && params[:account] == Current.user.id

          @key = params[:command]
          @owner = Provider.new(Current.user)
        end

        def eligible?(job)
          @owner.available(job, only: @key)[@key] == true
        end
      end
    end
  end
end
