module Api::V1::App::Admin
  class OperationsController < BaseController
    Provider = ::Actions::Providers::Administration
    Stale = Syrus::Host::Actions::Stale
    before_action :check_actor
    rescue_from Stale, MaintenanceTasks::Actions::TransitionConflict do
      render_error("stale_action", I18n.t("admin_operations.unavailable"), status: :conflict)
    end

    def force_fail
      mutate { |job| job.force_fail! }
      ::Admin::StuckItemsCache.clear!
    end

    def override_dependencies
      mutate { |job| job.force_run_dependencies!(user: Current.user) }
    end

    def release_hold
      reason = params.expect(:reason).to_s.strip
      raise Stale if reason.blank?
      # HoldRelease locks the workflow before the hold. Keep that order
      # when the shared action guard locks the reviewed record.
      reviewed_record.workflow.with_lock do
        mutate do |hold|
          ProviderRouting::HoldRelease.call(hold:, user: Current.user, reason:)
        end
      end
    end

    def revoke_invitation
      mutate(&:destroy!)
    end

    def pause_user
      mutate(audit: false) { |user| users.pause_scheduling(user.id) }
    end

    def resume_user
      mutate(audit: false) { |user| users.unpause_scheduling(user.id) }
    end

    def start_task
      mutate { |task| MaintenanceTasks::Actions.start!(task, user: Current.user) }
    end

    def pause_task
      mutate { |task| MaintenanceTasks::Actions.pause!(task, user: Current.user) }
    end

    def resume_task
      mutate { |task| MaintenanceTasks::Actions.resume!(task, user: Current.user) }
    end

    def cancel_task
      mutate { |task| MaintenanceTasks::Actions.cancel!(task, user: Current.user) }
    end

    def dismiss_task
      mutate { |task| MaintenanceTasks::Actions.dismiss!(task, user: Current.user) }
    end

    # These workflows own their own transactions and external effects. Check
    # the reviewed identity immediately before entering their existing guards.
    def cleanup_workspace
      workflow = reviewed_record
      raise Stale unless workflow.cleanup_workspace!
      audit!(workflow)
      render json: { ok: true }
    end

    def retry_step
      workflow = reviewed_record
      job = workflow.job
      mode = RetryJobs::Modes::FailedStep.new(job:, source_workflow_id: workflow.id)
      raise Stale unless mode.preflight.eligible?
      result = RecoveryInterventions::Perform.call(
        job:, source_workflow: workflow, action: mode.recovery_action, mode: "failed_step",
        actor_type: "operator", actor: Current.user, origin: "admin_api", reason: params[:reason], guidance: nil
      ) { |plan| mode.execute(plan:) }
      return render_error("retry_failed_step_unavailable", result.error, status: :unprocessable_content) unless result.success?

      render json: { workflow_id: result.workflow.id, run_id: result.run.id }
    end

    def probe_provider
      probe = Current.user.provider_probes.create!(params.expect(provider_probe: [ :provider, :worker_os ]))
      ProviderProbeJob.enqueue(probe)
      audit!(probe)
      render json: { id: probe.id }, status: :accepted
    rescue ActiveRecord::RecordInvalid
      render_error("invalid_provider_probe", I18n.t("api.admin.provider_probes.invalid"), status: :unprocessable_content)
    end

    def probe_options
      render json: { providers: AgentProviders.provider_keys, systems: ProviderProbe::WORKER_OSES }
    end

    private

    def check_actor
      raise Stale unless params[:account] == Current.user.id && !Current.delegated_repository_ids
    end

    def users
      ::Admin::Users::Payload.new(params:, actor: Current.user)
    end

    def target
      @target ||= ::Actions::Catalog.identity(params.expect(target: [ :type, :id, :revision ]).to_h) || raise(Stale)
    end

    def definition
      ::Actions::AdminTargets::BY_COMMAND.fetch(action_name)
    end

    def reviewed_record
      record = definition.relation.call.find(target.fetch(:id))
      raise Stale unless definition.eligible.call(record) &&
        definition.choice(record).slice(:type, :id, :revision) == target
      record
    end

    def mutate(audit: true)
      Syrus::Host::Actions.with_targets!(
        provider: Provider, command: "core.administration.#{action_name}", account: params[:account],
        targets: [ target ], type: definition.type, scope: ->(actor) { actor.admin? ? definition.relation.call : raise(Stale) },
        eligible: ->(_actor, record) { definition.eligible.call(record) }, revision: definition.method(:revision)
      ) do |_actor, records|
        yield records.first
        audit!(records.first) if audit
      end
      render json: { ok: true }
    end

    def audit!(record)
      AdminAction.log!(user: Current.user, action: action_name, params: { target_id: record.id, source: "actions" })
    end
  end
end
