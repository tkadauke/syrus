module Api
  module V1
    module App
      class JobLifecycleController < BaseController
        include JobActionReview

        def action_review
          return head :bad_request unless @job_action_options

          response.headers["Cache-Control"] = "private, no-store"
          render json: { options: @job_action_options }
        end

        def start
          job = find_job
          unless job.direct?
            render_error("validation_failed", lifecycle_t("direct_only"), status: :unprocessable_content)
            return
          end
          if job.closed?
            render_error("validation_failed", lifecycle_t("thread_closed"), status: :unprocessable_content)
            return
          end
          if job.backlog?
            render_error("validation_failed", lifecycle_t("backlogged"), status: :unprocessable_content)
            return
          end
          if job.active_runtime_work?
            render_error("validation_failed", lifecycle_t("run_active"), status: :unprocessable_content)
            return
          end
          if job.runs.exists?
            render_error("validation_failed", lifecycle_t("already_started"), status: :unprocessable_content)
            return
          end

          workflow = job.workflows.where(state: "queued", trigger_kind: "initial").order(:created_at).first ||
                     WorkUnits::Launcher.instantiate(kind: "initial", job: job)
          rendered_prompt = Prompts::DirectJob.new(
            prompt: job.issue_body.to_s,
            epic: job.epic,
            job: job,
            user: job.user,
            repository_ids: [ job.repository_id ]
          ).to_s
          result = WorkUnits::Launcher.start!(workflow, prompt: rendered_prompt)
          run = result.run

          if run
            render_job(job.reload, message: lifecycle_t("initial_enqueued"), changed: [ "workflows", "runs" ], tab: "workflows")
          else
            render_error("validation_failed", start_blocked_message(workflow.reload), status: :unprocessable_content)
          end
        end

        def release_from_backlog
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          unless job.backlog?
            render_error("validation_failed", lifecycle_t("release_backlog_only"), status: :unprocessable_content)
            return
          end
          if job.active_runtime_work?
            render_error("validation_failed", lifecycle_t("run_active"), status: :unprocessable_content)
            return
          end
          unless job.may_release_from_backlog?
            render_error("validation_failed", lifecycle_t("release_unavailable", slug: job.slug, state: job.state), status: :unprocessable_content)
            return
          end

          job.release_from_backlog!
          render_job(job.reload, message: lifecycle_t("released_from_backlog"), changed: [ "state", "workflows", "runs" ], tab: "workflows")
        end

        def move_to_backlog
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          unless job.may_move_to_backlog?
            render_error("validation_failed", lifecycle_t("move_to_backlog_unavailable", slug: job.slug), status: :unprocessable_content)
            return
          end

          job.move_to_backlog!
          render_job(job.reload, message: lifecycle_t("moved_to_backlog"), changed: [ "state" ])
        end

        # A Job the classifier could not place needs a person to say what it is.
        # Accept means "yes, work on this": the classifier's non-opinion stops
        # mattering and the Job resumes the normal path out of triage.
        def accept_triage
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          unless job.awaiting_triage_decision?
            render_error("validation_failed", lifecycle_t("not_awaiting_triage", slug: job.slug), status: :unprocessable_content)
            return
          end

          if job.triaging_reason_placement_confirmation?
            decision = params[:placement_decision].to_s
            unless %w[suggested linux].include?(decision)
              render_error("validation_failed", lifecycle_t("placement_decision_required"), status: :unprocessable_content)
              return
            end
            job.accept_placement_confirmation!(decision)
          else
            job.accept_triage!
          end
          render_job(job.reload, message: lifecycle_t("accepted"), changed: [ "state", "runs" ])
        end

        def override_planned_execution
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          PlannedExecutionOverrides::Operation.new(
            job: job,
            profile: params[:profile],
            actor: current_user,
            reason: params[:reason],
            provenance: "job_ui",
            expected_revision: params[:entity_revision]
          ).apply!
          render_job(job.reload, message: lifecycle_t("planned_execution_updated"), changed: [ "planned_execution", "workflows", "runs" ])
        rescue ArgumentError => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        end

        # And reject means "no". Closed as `cancelled` rather than one of the
        # successful reasons -- nothing was delivered.
        def reject_triage
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          unless job.awaiting_triage_decision?
            render_error("validation_failed", lifecycle_t("not_awaiting_triage", slug: job.slug), status: :unprocessable_content)
            return
          end

          StateTransition.with_source(
            "operator", user: Current.user, reason: "cancelled",
            metadata: { "actor_type" => "human", "actor_id" => Current.user.id, "via" => "UI" }
          ) { job.reject_triage! }
          render_job(job.reload, message: lifecycle_t("rejected"), changed: [ "state" ])
        end

        def run_again
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          ctx = params[:retry_context].presence || params[:replay_context]
          ctx = ctx.to_s.strip
          artifacts = ctx.present? ? { "replay_context" => ctx } : nil
          agent_provider = params[:agent_provider].to_s.presence

          mode = RetryJobs::Modes::Auto.new(job: job)
          preflight = mode.preflight
          unless preflight.eligible?
            render_error("repair_unavailable", preflight.message, status: :unprocessable_content)
            return
          end

          selected_workflow = job.workflows.find_by(id: params[:branch_divergence_workflow_id])
          source_workflow = selected_workflow&.artifact("branch_divergence").present? ? selected_workflow : job.latest_workflow
          result = Job.transaction do
            job.lock!
            locked_preflight = mode.preflight
            raise ArgumentError, locked_preflight.message unless locked_preflight.eligible?
            mark_branch_divergence_retry_choice!(job)
            RecoveryInterventions::Perform.call(
              job:, source_workflow:, action: "rerun_check", mode: "auto",
              actor_type: "operator", actor: Current.user, origin: "job_page",
              reason: params[:reason], guidance: ctx.presence
            ) do
              RetryWorkflowEnqueuer.call(
                job: job,
                artifacts: artifacts,
                agent_provider: agent_provider,
                provider_validation: :retry_alternate
              )
            end
          end
          unless result.success?
            render_error("validation_failed", result.error, status: :unprocessable_content)
            return
          end
          Metrics::ProductUsage.record(:job_retried)
          notice = agent_provider.present? ? lifecycle_t("retry_enqueued_with_provider", provider: agent_provider.titleize) : lifecycle_t("retry_enqueued")
          render_job(job.reload, message: notice, changed: [ "workflows", "runs" ], tab: "workflows")
        rescue ArgumentError => e
          render_error("repair_unavailable", e.message, status: :unprocessable_content)
        end

        def retry_implementation
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          agent_provider = params[:agent_provider].to_s.presence
          mode = RetryJobs::Modes::Implementation.new(
            job: job,
            agent_provider: agent_provider,
            retry_context: params[:retry_context].presence || params[:replay_context]
          )
          preflight = mode.preflight
          unless preflight.eligible?
            render_error("validation_failed", preflight.message, status: :unprocessable_content)
            return
          end

          source_workflow = job.workflows.find_by(id: preflight.details["source_workflow_id"])
          guidance = params[:retry_context].presence || params[:replay_context]
          result = RecoveryInterventions::Perform.call(
            job:, source_workflow:, action: "repair", mode: "implementation",
            actor_type: "operator", actor: Current.user, origin: "job_page",
            reason: params[:reason], guidance:
          ) { mode.execute }
          unless result.success?
            render_error("validation_failed", result.error, status: :unprocessable_content)
            return
          end

          Metrics::ProductUsage.record(:job_retried)
          notice = agent_provider.present? ? lifecycle_t("retry_enqueued_with_provider", provider: agent_provider.titleize) : lifecycle_t("retry_enqueued")
          render_job(job.reload, message: notice, changed: [ "workflows", "runs" ], tab: "workflows")
        end

        def restart
          job = find_mutable_job
          return unless authorize_job_mutation!(job)
          source_workflow = job.latest_workflow
          if (refusal = RestartJobs::Operation.preflight(job))
            render_error("repair_unavailable", refusal, status: :unprocessable_content)
            return
          end
          new_job = nil
          RecoveryInterventions::Perform.call(
            job:, source_workflow:, action: "restart", mode: "restart",
            actor_type: "operator", actor: Current.user, origin: "job_page", reason: params[:reason]
          ) do
            StateTransition.with_source(
              "operator", user: Current.user, reason: "superseded",
              metadata: { "actor_type" => "human", "actor_id" => Current.user.id, "via" => "UI" }
            ) { new_job = RestartJobs::Operation.new(job:, user: Current.user).call }

            broadcast_job_change(job.reload, [ "state" ])
            broadcast_job_change(new_job.reload, [ "created" ])
            RecoveryInterventions::Result.for_workflow(new_job.latest_workflow)
          end
          render json: job_payload(
            new_job,
            message: lifecycle_t("started_over"),
            tab: nil
          ).merge(
            old_job: job_json(job.reload),
            redirect_to: job_path(new_job)
          ), status: :created
        end

        # Keeps the same Job (id, Epic membership, dependency edges, history) and
        # returns it to its initial workflow on the current base. Unlike
        # #restart, which closes this Job as replaced and creates a new one.
        def reset
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          refusal = ResetJobs::Operation.preflight(job)
          if refusal
            render_error("validation_failed", refusal, status: :unprocessable_content)
            return
          end
          unless job.failed?
            render_error("validation_failed", lifecycle_t("reset_failed_only", slug: job.slug), status: :unprocessable_content)
            return
          end

          reason = params[:reason].presence || lifecycle_t("reset_reason", user: Current.user.try(:display_name) || Current.user.id)
          source_workflow = job.latest_workflow
          RecoveryInterventions::Perform.call(
            job:, source_workflow:, action: "restart", mode: "restart",
            actor_type: "operator", actor: Current.user, origin: "job_page", reason:
          ) do
            ResetJobs::Operation.new(job:, user: Current.user, reason:).call
            RecoveryInterventions::Result.for_workflow(job.latest_workflow)
          end
          render_job(job.reload, message: lifecycle_t("reset_done", slug: job.slug), changed: [ "state", "workflows", "runs" ], tab: "workflows")
        end

        def cancel
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          if job.closed?
            render_error("validation_failed", lifecycle_t("already_closed"), status: :unprocessable_content)
            return
          end

          StateTransition.with_source(
            "operator", user: Current.user, reason: "cancelled",
            metadata: { "actor_type" => "human", "actor_id" => Current.user.id, "via" => "UI" }
          ) { job.cancel_active_runs_and_close!("cancelled") }
          render_job(job.reload, message: lifecycle_t("cancellation_requested"), changed: [ "state", "runs" ])
        end

        def close
          return head :bad_request unless params.key?(:action_account)

          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          reason = params[:closure_reason]
          note = params[:note].is_a?(String) ? params[:note].strip : ""
          if note.length > 1_000 || (Job::ClosureReason.fetch(reason).requires_note && note.blank?)
            return render_error("validation_failed", lifecycle_t("closure_note_invalid"), status: :unprocessable_content)
          end

          Repairs::JobOperation.with_execution_lock(job, Current.user) do
            unless job.may_close? && job.entity_revision.to_s == params[:expected_revision].to_s
              raise PendingActions::PreconditionMoot, I18n.t("api.base.stale_job")
            end

            StateTransition.with_source("operator", user: Current.user, reason:,
              metadata: { "actor_type" => "human", "actor_id" => Current.user.id, "via" => "UI" }) do
              job.cancel_active_execution!
              job.close_with_reason!(reason, note:)
            end
          end
          render_job(job.reload, message: lifecycle_t("job_declined"), changed: [ "state", "runs" ])
        rescue PendingActions::PreconditionMoot => e
          render_error("stale_job", e.message, status: :conflict)
        end

        def file_question_fix
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          reviewed = if params.key?(:action_account)
            { reviewed_workflow_id: params[:workflow_id].to_i, reviewed_question_ids: params[:question_ids].to_s.split(",").map(&:to_i) }
          else
            {}
          end
          result = AgentQuestions::FileFixJob.call(job:, actor: Current.user, **reviewed)
          render_job(job.reload, message: lifecycle_t("question_fix_filed", slug: result.job.slug), changed: [ "dependencies" ])
        rescue ActiveRecord::RecordInvalid => e
          render_error("validation_failed", e.record.errors.full_messages.to_sentence, status: :unprocessable_content)
        rescue AgentQuestions::FileFixJob::StaleQuestions => e
          render_error("stale_questions", e.message, status: :conflict)
        rescue AgentQuestions::FileFixJob::RetryFailed => e
          render_error("validation_failed", e.message, status: :unprocessable_content)
        end

        # Cancels (or dismisses, when already blocked) one auxiliary workflow.
        # Reuses WorkUnits::WorkflowCancellation so Runs are cancelled and the
        # WorkUnit and its locks are retired together.
        def dismiss_workflow
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          workflow = job.workflows.find_by(id: params[:workflow_id])
          unless workflow
            render_error("not_found", lifecycle_t("workflow_not_found"), status: :not_found)
            return
          end
          unless Workflow::TriggerKind.implemented_state_compatible?(workflow.trigger_kind)
            render_error("validation_failed", lifecycle_t("dismiss_auxiliary_only"), status: :unprocessable_content)
            return
          end
          unless workflow.operator_dismissable?
            render_job(job.reload, message: lifecycle_t("workflow_already_finished", slug: workflow.slug, state: workflow.state), changed: [])
            return
          end

          WorkUnits::WorkflowCancellation.cancel!(
            workflow,
            reason: Workflow::DISMISSED_BY_OPERATOR_REASON,
            artifacts: { "cancelled_reason" => Workflow::DISMISSED_BY_OPERATOR_REASON, "dismissed_by_user_id" => Current.user.id }
          )
          job.reload.clear_needs_attention!(reason: "agent_cannot_proceed") unless job.workflows.where(state: "blocked").where.not(id: workflow.id).exists?
          render_job(job.reload, message: lifecycle_t("workflow_dismissed", slug: workflow.slug), changed: [ "state", "workflows", "runs" ], tab: "workflows")
        end

        def stop_landing
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          unless job.landing?
            render_error("validation_failed", lifecycle_t("not_landing"), status: :unprocessable_content)
            return
          end

          job.stop_landing!
          render_job(job.reload, message: lifecycle_t("landing_stopped"), changed: [ "state", "workflows", "runs" ])
        end

        def approve
          job = find_mutable_job
          return unless authorize_job_review!(job)
          unless params[:expected_revision].present?
            return render_error("expected_revision_required", I18n.t("api.base.approval_job_changed"), status: :conflict)
          end
          expected_revision = params[:expected_revision].to_i
          result = Jobs::ApprovalCommand.call(job:, user: Current.user, require_auto_merge: true, expected_revision:)
          return render_error("approval_revision_mismatch", I18n.t("api.base.approval_job_changed"), status: :conflict) if result.stale?
          if result.retryable?
            return render_error("approval_retryable", lifecycle_t("approval_retryable"), status: :service_unavailable)
          end

          message = if result.status == :approval_recorded
            lifecycle_t("approval_recorded")
          elsif result.already_applied?
            lifecycle_t("approval_already_applied")
          else
            [ lifecycle_t("approved"), lifecycle_t("approval_follow_up") ].join(" ")
          end
          changed = [ "state", "approval" ]
          # The command reloads the Job after its last write.
          render_job(result.job, message:, changed:)
        rescue Jobs::ApprovalCommand::AutoMergeDisabled
          render_error("validation_failed", lifecycle_t("auto_merge_disabled", slug: job.repository.slug), status: :unprocessable_content)
        rescue ArgumentError => e
          render_error("validation_failed", lifecycle_t("approval_forbidden"), status: :unprocessable_content)
        end

        def unapprove
          job = find_mutable_job
          return unless authorize_job_review!(job)
          unless job.may_unapprove?
            render_error("validation_failed", lifecycle_t("unapprove_unavailable"), status: :unprocessable_content)
            return
          end

          github_note = Job::ApprovalUnapprover.call(job: job, user: Current.user).message
          render_job(job.reload, message: [ lifecycle_t("unapproved"), github_note ].compact.join(" "), changed: [ "state", "approval" ])
        end

        # The investigation-Job counterpart to #approve: there is no PR to
        # land, so reviewing a completed investigation ends here instead --
        # an explicit operator action closes the Job successfully with
        # closure_reason: "investigation_reported". See Workflows::Investigation.
        def close_investigation
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          unless job.investigation? && job.implemented?
            render_error("validation_failed", lifecycle_t("close_investigation_unavailable"), status: :unprocessable_content)
            return
          end

          job.close_with_reason!(Job::INVESTIGATION_REPORTED_CLOSURE_REASON)
          render_job(job.reload, message: lifecycle_t("investigation_closed"), changed: [ "state" ])
        end

        def reopen
          job = find_mutable_job
          return unless authorize_job_mutation!(job)
          unless job.may_reopen?
            render_error("validation_failed", lifecycle_t("not_closed"), status: :unprocessable_content)
            return
          end

          prior_reason = job.closure_reason
          job.reopen!
          job.save!
          render_job(job.reload, message: reopen_notice(prior_reason), changed: [ "state" ])
        end

        def repair
          job = find_mutable_job
          return unless authorize_job_mutation!(job)

          operation = params[:operation].to_s
          if %w[rebuild_train eject_member].include?(operation)
            train = MergeTrain.where(id: MergeTrainMember.where(job_id: job.id).select(:merge_train_id)).find(params[:train_id])
            if current_invocation_context && restrict_invocation_relation(train.jobs).count != train.members.count
              raise ActiveRecord::RecordNotFound
            end
            eject = job.id if operation == "eject_member"
            if params[:preview] == true
              Repairs::Train.new(train, eject:).verify!(Current.user)
              return render json: { verified: true }
            end
            workflow = LandingRetrier.repair!(train:, user: Current.user, origin: "UI", eject:)
            return render json: { workflow_id: workflow.id }
          end

          Repairs::JobOperation.call(job:, operation:, user: Current.user, origin: "UI", work_unit_id: params[:work_unit_id])
          render_job(job.reload, message: I18n.t("repairs.#{operation}.done"), changed: %w[state manual_pause workflows runs])
        rescue PendingActions::PreconditionMoot => error
          render_error(error.reason_code, error.message, status: :unprocessable_content)
        end

        def pause
          job = find_mutable_job
          return unless authorize_job_mutation!(job)
          if job.closed?
            render_error("validation_failed", lifecycle_t("pause_closed"), status: :unprocessable_content)
            return
          end
          if job.manual_paused?
            render_job(job.reload, message: lifecycle_t("already_paused"), changed: [ "manual_pause" ])
            return
          end

          JobManualPause.pause!(job, by_user: Current.user)
          render_job(job.reload, message: lifecycle_t("paused"), changed: [ "manual_pause" ])
        end

        def unpause
          job = find_mutable_job
          return unless authorize_job_mutation!(job)
          unless job.manual_paused?
            render_job(job.reload, message: lifecycle_t("not_paused"), changed: [ "manual_pause" ])
            return
          end

          JobManualPause.unpause!(job)
          render_job(job.reload, message: lifecycle_t("unpaused"), changed: [ "manual_pause", "workflows", "runs" ])
        end

        def open_in_local_mode
          unless Feature.local_mode_enabled?
            render_error("forbidden", lifecycle_t("local_mode_disabled"), status: :forbidden)
            return
          end

          job = find_mutable_job
          return unless authorize_job_mutation!(job)
          unless job.implemented? || job.approved?
            render_error("validation_failed", lifecycle_t("local_mode_state_unavailable"), status: :unprocessable_content)
            return
          end
          if job.linked_chat_id.present?
            render_error("validation_failed", lifecycle_t("local_mode_already_linked"), status: :unprocessable_content)
            return
          end

          chat_id = params[:chat_id].presence
          chat = if chat_id
            Current.user.accessible_chat_sessions.find_by(id: chat_id, mode: "local")
          else
            Current.user.accessible_chat_sessions.where(mode: "local").order(updated_at: :desc).first
          end

          unless chat
            render_error("validation_failed", lifecycle_t("local_mode_chat_missing"), status: :unprocessable_content)
            return
          end

          ApplicationRecord.transaction do
            if job.approved?
              Job::ApprovalUnapprover.call(job: job, user: Current.user)
            end
            job.linked_chat_id = chat.id
            job.enter_local_mode!
            job.save!
          end

          render_job(job.reload, message: lifecycle_t("local_mode_opened"), changed: [ "state" ])
        end

        def cancel_local_mode
          unless Feature.local_mode_enabled?
            render_error("forbidden", lifecycle_t("local_mode_disabled"), status: :forbidden)
            return
          end

          job = find_mutable_job
          return unless authorize_job_mutation!(job)
          unless job.coding?
            render_error("validation_failed", lifecycle_t("not_coding"), status: :unprocessable_content)
            return
          end

          ApplicationRecord.transaction do
            job.linked_chat_id = nil
            if job.pr_number.present?
              job.exit_local_mode!
              job.save!
            else
              job.save!
              job.cancel_active_runs_and_close!("local_mode_cancelled")
            end
          end

          render_job(job.reload, message: lifecycle_t("local_mode_cancelled"), changed: [ "state" ])
        end

        private

        def mark_branch_divergence_retry_choice!(job)
          workflow_id = params[:branch_divergence_workflow_id].presence
          return unless workflow_id

          workflow = job.workflows.find_by(id: workflow_id)
          return unless workflow&.artifact("branch_divergence").present?
          return if workflow.artifact("branch_divergence_recovery").present?

          result = BranchDivergenceRecovery.retry_from_current_pr_branch!(
            workflow: workflow,
            user: Current.user,
            cancel_stale_retry_workflows: false
          )
          raise ArgumentError, result.error unless result.success?
        end

        def find_job
          find_job_by_ref(Job.visible_to(Current.user, scope: Current.user.jobs).includes(:repository), params[:job_id])
        end

        # Mutations other than the creator-only initial start resolve through
        # the repository-membership-based JobPolicy::Scope. The policy gate
        # below then distinguishes read access from write access.
        def find_mutable_job
          scope = Current.user.admin? ? Job.visible_to(Current.user, scope: Job.all) : policy_scope(Job)
          scope = restrict_invocation_relation(scope)
          find_job_by_ref(scope.includes(:repository), params[:job_id])
        end

        def render_job(job, message:, changed:, tab: nil)
          broadcast_job_change(job, changed)
          render json: job_payload(job, message: message, tab: tab)
        end

        def broadcast_job_change(job, changed)
          AppEvents.broadcast(
            user: Current.user,
            type: "updated",
            resource: "job",
            id: job.id,
            changed: changed
          )
        end

        def job_payload(job, message:, tab:)
          {
            message: message,
            job: job_json(job),
            paths: {
              job_path: tab ? job_path(job, tab: tab) : job_path(job)
            }
          }
        end

        def job_json(job)
          {
            id: job.id,
            state: job.state,
            closure_reason: job.closure_reason,
              agent_provider: job.workflow_agent_provider,
              job_provider_setting: job.job_provider_setting,
              provider_availability: ::App::ProviderAvailability.for_user(Current.user, job.workflow_agent_provider),
            approved_at: job.approved_at&.iso8601,
            approved_via: job.approved_via,
            approved_by_user_id: job.approved_by_user_id
          }
        end

        def start_blocked_message(workflow)
          reason = WorkUnits::StartBlock.for(workflow).reason || workflow.artifact("start_cancelled_reason")
          if reason.present?
            lifecycle_t("start_blocked", reason: display_start_blocked_reason(reason))
          else
            lifecycle_t("start_blocked_unknown")
          end
        end

        def display_start_blocked_reason(reason)
          case reason.to_s
          when "admission_control", StepDispatcher::ADMISSION_BLOCK_REASON
            lifecycle_t("blocked_reasons.admission_control")
          else
            reason.to_s.tr("_", " ")
          end
        end

        def reopen_notice(prior_reason)
          base = lifecycle_t("reopened")
          case prior_reason
          when "syrus_stop"
            "#{base} #{lifecycle_t('reopened_syrus_stop')}"
          when "pr_merged", "pr_closed"
            "#{base} #{lifecycle_t('reopened_pr_state')}"
          else
            base
          end
        end

        def lifecycle_t(key, **options)
          I18n.t("api.job_lifecycle.#{key}", **options)
        end
      end
    end
  end
end
