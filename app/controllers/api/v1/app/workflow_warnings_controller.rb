module Api
  module V1
    module App
      class WorkflowWarningsController < BaseController
        def file_job
          return unless job = find_mutable_job

          warning = find_warning(job)
          return unless warning

          result = WorkflowWarnings::FileFixJob.call(warning: warning, actor: Current.user, prompt: params[:prompt])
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

          unless warning.dismiss!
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

          result = PostImplementationReviewRecovery.retry(warning: warning, actor: Current.user)
          unless result.success?
            render_error("validation_failed", result.error, status: :unprocessable_content)
            return
          end

          render json: { message: "Post-implementation review retry enqueued.", warning: warning_json(result.warning.reload), workflow_id: result.workflow.id }
        end

        def skip_review
          return unless job = find_mutable_job
          return unless warning = find_warning(job)

          result = PostImplementationReviewRecovery.skip(warning: warning, actor: Current.user)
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
          if params[:from_actions]
            stale = params[:action_revision] != warning.updated_at.iso8601(6)
            recovery = warning.kind == PostImplementationReviewFailure::KIND
            if %w[retry_review skip_review].include?(action_name) && ::Actions::Providers::JobWorkspace.retry_active?(job)
              render_error("review_running", I18n.t("api.base.review_running"), status: :conflict)
              return nil
            end
            if stale || !warning.pending? || warning.created_job_id || (recovery && action_name == "dismiss")
              render_error("conflict", I18n.t("api.base.stale_job"), status: :conflict)
              return nil
            end
          end
          warning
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
