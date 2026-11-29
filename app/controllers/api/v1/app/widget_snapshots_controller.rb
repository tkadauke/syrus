module Api
  module V1
    module App
      class WidgetSnapshotsController < BaseController
        LIMIT = 4
        ATTENTION_KINDS = %w[approval_request agent_question_asked job_failed].freeze

        def show
          jobs = policy_scope(Job)
          render json: {
            generated_at: Time.current.iso8601,
            running: job_items(jobs.where(state: "running").order(updated_at: :desc, id: :desc)),
            recent: job_items(jobs.order(updated_at: :desc, id: :desc)),
            attention: attention_items(jobs)
          }
        end

        private

        def job_items(scope)
          scope.limit(LIMIT).pluck(:id, :issue_title, :state, :updated_at).map do |id, title, state, updated_at|
            {
              id: id,
              title: title.to_s.truncate(90),
              state: state,
              path: Rails.application.routes.url_helpers.job_path(id),
              updated_at: updated_at.iso8601
            }
          end
        end

        def attention_items(jobs)
          Current.user.notifications.unread
            .where(kind: ATTENTION_KINDS, job_id: jobs.select(:id))
            .includes(:job)
            .recent
            .limit(LIMIT)
            .map do |notification|
              {
                id: notification.id,
                kind: notification.kind,
                title: notification.job&.title.to_s.truncate(90),
                path: notification.target_path.presence || Rails.application.routes.url_helpers.job_path(notification.job_id),
                created_at: notification.created_at.iso8601
              }
            end
        end
      end
    end
  end
end
