module Api
  module V1
    module App
      class PendingFeedbackController < BaseController
        include ReviewActionGuard
        around_action :guard_review_action

        def index
          job = find_readable_job
          comments = pending_comments(job)
          revision = ::Actions::Review::PullRequest.new(Current.user, job).revision if comments.any?
          render json: {
            job_id: job.id,
            feedback_policy: job.repository.feedback_policy,
            comments: comments.map { |c| comment_json(c, revision) }
          }
        end

        def apply
          return unless job = find_mutable_job

          comment = find_pending_comment(job)
          return unless comment

          result = ChatFeedbackSubmission.call(
            job: job,
            feedback: comment.body.to_s,
            allowed_states: %w[implemented failed],
            extra_artifacts: feedback_source_artifacts(comment, "apply")
          )

          unless result.success?
            render_error("validation_failed", result.error, status: :unprocessable_content)
            return
          end

          comment.mark_handling_started!(workflow: result.workflow, by: "operator:apply")

          render json: {
            message: "Feedback applied.",
            workflow: { id: result.workflow.id, state: result.workflow.state }
          }, status: :created
        end

        def ignore
          return unless job = find_mutable_job

          comment = find_pending_comment(job)
          return unless comment

          comment.mark_ignored!
          job.reload
          render json: {
            job: { id: job.id },
            actions: ::App::JobDetailPayload.actions_payload(job: job, user: Current.user)[:actions]
          }
        end

        def replace
          return unless job = find_mutable_job

          comment = find_pending_comment(job)
          return unless comment

          body = params[:body].to_s.strip
          if body.blank?
            render_error("validation_failed", "Replacement text can't be blank.", status: :unprocessable_content)
            return
          end

          result = ChatFeedbackSubmission.call(
            job: job,
            feedback: body,
            allowed_states: %w[implemented failed],
            extra_artifacts: feedback_source_artifacts(comment, "replace")
          )

          unless result.success?
            render_error("validation_failed", result.error, status: :unprocessable_content)
            return
          end

          comment.mark_handling_started!(workflow: result.workflow, by: "operator:replace")

          render json: {
            message: "Feedback applied with replacement text.",
            workflow: { id: result.workflow.id, state: result.workflow.state }
          }, status: :created
        end

        def retry
          return unless job = find_mutable_job

          comment = pending_comments(job).detect { |candidate| candidate.id == params[:id].to_i }
          unless comment&.retryable_handling?
            render_error("not_found", "Comment not found or not retryable.", status: :not_found)
            return
          end

          if active_feedback_workflow_for?(job, comment)
            render_error("conflict", "A feedback workflow is already queued or running for this comment.", status: :conflict)
            return
          end

          result = retry_feedback_handling(job, comment)
          unless result.success?
            render_error("validation_failed", result.error, status: :unprocessable_content)
            return
          end

          comment.mark_handling_started!(workflow: result.workflow, by: "operator:retry")

          render json: {
            message: "Retry addressing PR feedback started.",
            workflow: { id: result.workflow.id, state: result.workflow.state }
          }, status: :created
        end

        private

        def find_readable_job
          find_readable_job_by_ref
        end

        def find_mutable_job
          find_mutable_job_by_ref
        end

        def find_pending_comment(job)
          comment = pending_comments(job).detect { |candidate| candidate.id == params[:id].to_i }
          unless comment
            render_error("not_found", "Comment not found or already actioned.", status: :not_found)
            return nil
          end
          comment
        end

        def pending_comments(job)
          scope = job.repository.feedback_policy_confirm? ?
            job.pr_review_comments.pending_for_operator_review :
            job.pr_review_comments.retryable_handling_review
          scope.order(:comment_created_at, :id)
        end

        def comment_json(comment, revision)
          {
            id: comment.id,
            review_action_revision: ::Actions::Review::Feedback.revision(comment, revision),
            github_handle: comment.github_handle,
            attributed_to: comment.attributed_to,
            pr_type: comment.pr_type,
            comment_kind: comment.comment_kind,
            body: comment.body,
            comment_created_at: comment.comment_created_at&.iso8601,
            handling_state: comment.handling_state || "pending",
            handling_workflow_id: comment.handling_workflow_id,
            handling_failed_at: comment.handling_failed_at&.iso8601,
            handling_failure_reason: comment.handling_failure_reason,
            classification: comment.classification_audit,
            retryable: comment.retryable_handling?
          }
        end

        def feedback_source_artifacts(comment, action)
          {
            "feedback_source" => {
              "pr_review_comment_id" => comment.id,
              "attributed_to" => comment.attributed_to,
              "github_handle" => comment.github_handle,
              "action" => action,
              "confirmed_by" => "operator"
            }
          }
        end

        def active_feedback_workflow_for?(job, comment)
          job.active_runtime_workflows.any? do |workflow|
            next false unless workflow.trigger_kind.in?(Workflow::TriggerKind.feedback_values)

            workflow_references_comment?(workflow, comment)
          end
        end

        def workflow_references_comment?(workflow, comment)
          Array(workflow.artifact("pr_review_comment_ids")).map(&:to_i).include?(comment.id) ||
            workflow.artifact("feedback_source").to_h["pr_review_comment_id"].to_i == comment.id
        end

        RETRY_WORK_KINDS = {
          "pr_comment" => "pr_comment",
          "external_pr_feedback" => "external_pr_feedback"
        }.freeze
        private_constant :RETRY_WORK_KINDS

        def retry_feedback_handling(job, comment)
          original = comment.handling_workflow
          work_kind = RETRY_WORK_KINDS[original&.trigger_kind]
          if work_kind
            artifacts = original.artifacts.to_h.deep_dup
            artifacts["pr_feedback_iteration"] = job.workflows.where(trigger_kind: Workflow::TriggerKind.feedback_values).count + 1
            artifacts["pr_review_comment_ids"] = Array(artifacts["pr_review_comment_ids"]).map(&:to_i).presence || [ comment.id ]
            workflow = WorkUnits::Launcher.instantiate(kind: work_kind, job: job, artifacts: artifacts)
            WorkUnits::Launcher.start!(workflow)
            ChatFeedbackSubmission::Result.new(workflow: workflow, error: nil)
          else
            artifacts = original&.artifacts.to_h
            source = artifacts["feedback_source"].to_h.presence || feedback_source_artifacts(comment, "retry")["feedback_source"]
            source = source.merge("action" => "retry", "confirmed_by" => "operator")
            ChatFeedbackSubmission.call(
              job: job,
              feedback: artifacts["chat_feedback"].presence || comment.body.to_s,
              allowed_states: %w[implemented failed],
              extra_artifacts: { "feedback_source" => source }
            )
          end
        rescue WorkUnits::Launcher::LockConflict
          ChatFeedbackSubmission::Result.new(workflow: nil, error: "a #{work_kind} workflow is already queued or running for this job")
        end
      end
    end
  end
end
