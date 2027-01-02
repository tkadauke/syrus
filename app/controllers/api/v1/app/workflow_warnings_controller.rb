module Api
  module V1
    module App
      class WorkflowWarningsController < BaseController
        class StaleWarning < StandardError; end
        class ReviewRunning < StandardError; end

        rescue_from StaleWarning do
          render_error("conflict", I18n.t("api.base.stale_job"), status: :conflict)
        end

        rescue_from ReviewRunning do
          render_error("review_running", I18n.t("api.base.review_running"), status: :conflict)
        end

        def file_job
          return unless job = find_mutable_job

          warning = find_warning(job)
          return unless warning

          result = WorkflowWarnings::FileFixJob.call(warning: warning, actor: Current.user, prompt: params[:prompt], &action_guard)
          unless result.ok?
            render_error("validation_failed", result.message, status: :unprocessable_content)
            return
          end

          render json: {
            message: result.message,
            warning: warning_json(result.warning),
            job: created_job_summary_json(result.job)
          }, status: :created
        end

        def dismiss
          return unless job = find_mutable_job

          warning = find_warning(job)
          return unless warning

          dismissed = warning.with_lock do
            action_guard&.call(warning)
            warning.dismiss!
          end
          unless dismissed
            render_error("validation_failed", "Warning cannot be dismissed (already dismissed).", status: :unprocessable_content)
            return
          end

          render json: {
            message: "Warning dismissed.",
            warning: warning_json(warning.reload)
          }
        end

        def retry_review
          return unless job = find_mutable_job
          return unless warning = find_warning(job)

          result = PostImplementationReviewRecovery.retry(warning: warning, actor: Current.user, &action_guard)
          unless result.success?
            render_error("validation_failed", result.error, status: :unprocessable_content)
            return
          end

          render json: { message: "Post-implementation review retry enqueued.", warning: warning_json(result.warning.reload), workflow_id: result.workflow.id }
        end

        def skip_review
          return unless job = find_mutable_job
          return unless warning = find_warning(job)

          result = PostImplementationReviewRecovery.skip(warning: warning, actor: Current.user, &action_guard)
          unless result.success?
            render_error("validation_failed", result.error, status: :unprocessable_content)
            return
          end

          render json: { message: "Post-implementation review acknowledged and skipped.", warning: warning_json(result.warning.reload) }
        end

        private

        def find_mutable_job
          find_mutable_job_by_ref
        end

        def find_warning(job)
          warning = job.workflow_warnings.find_by(id: params[:id])
          unless warning
            render_error("not_found", "Warning not found.", status: :not_found)
            return nil
          end
          warning
        end

        # Run after the owner acquires its write lock, including the filing
        # service's process mutex. Ordinary requests keep their idempotency.
        def action_guard
          return unless params[:from_actions]

          lambda do |warning|
            raise StaleWarning unless warning.pending? && !warning.created_job_id && params[:action_revision] == warning.updated_at.iso8601(6)
            raise StaleWarning if action_name == "dismiss" && warning.kind == PostImplementationReviewFailure::KIND
            raise StaleWarning if action_name == "file_job" && warning.suggested_prompt.blank?
            if %w[retry_review skip_review].include?(action_name) && ::Actions::Providers::JobWorkspace.retry_active?(warning.job)
              raise ReviewRunning
            end
          end
        end

        def warning_json(warning)
          {
            id: warning.id,
            kind: warning.kind,
            severity: warning.severity,
            title: warning.redacted_title,
            evidence: warning.redacted_evidence,
            suggested_prompt: warning.redacted_suggested_prompt,
            state: warning.state,
            step_id: warning.step_id,
            created_job_id: warning.created_job_id,
            created_at: warning.created_at&.iso8601
          }
        end

        def created_job_summary_json(job)
          {
            id: job.id,
            slug: job.slug,
            title: job.issue_title,
            state: job.state,
            job_path: job_path(job)
          }
        end
      end
    end
  end
end
