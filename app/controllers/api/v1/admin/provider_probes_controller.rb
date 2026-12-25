module Api
  module V1
    module Admin
      # Starts and reads provider probes: a real start of an agent provider on a
      # worker of the requested OS, with a tiny prompt that must call one MCP
      # tool. Probes are their own records and never create a Job.
      #
      #   POST /api/v1/admin/provider_probes      { provider, worker_os } -> 202 { id, status }
      #   GET  /api/v1/admin/provider_probes/:id  -> status plus, once completed, the typed result
      #
      # `result` is one of passed, start_failed, tool_not_called, wrong_arguments,
      # timeout or provider_error; `code` carries the typed code behind
      # start_failed and provider_error.
      class ProviderProbesController < BaseController
        def create
          provider = params[:provider].to_s
          worker_os = params[:worker_os].to_s
          return render_error("invalid_provider", I18n.t("api.provider_probes.invalid_provider"), status: :unprocessable_content) unless provider_known?(provider)
          return render_error("invalid_worker_os", I18n.t("api.provider_probes.invalid_worker_os"), status: :unprocessable_content) unless ProviderProbe::WORKER_OS.include?(worker_os)
          return render_error("no_capable_worker", I18n.t("api.provider_probes.no_capable_worker"), status: :unprocessable_content) unless ProviderProbes::WorkerQueue.live?(worker_os)

          probe = ProviderProbe.request!(provider: provider, worker_os: worker_os, requested_by: current_api_user)
          ProviderProbeJob.set(queue: ProviderProbes::WorkerQueue.for(worker_os)).perform_later(probe.id)
          render json: serialize(probe), status: :accepted
        end

        def show
          probe = ProviderProbe.find_by(id: params[:id])
          return render_error("not_found", I18n.t("api.provider_probes.not_found"), status: :not_found) unless probe

          render json: serialize(probe.expire_if_overdue!)
        end

        private

        def provider_known?(provider)
          AgentProviders.for(provider)
          true
        rescue AgentProviders::ConfigurationError
          false
        end

        def serialize(probe)
          {
            id: probe.id,
            provider: probe.provider,
            worker_os: probe.worker_os,
            status: probe.status,
            result: probe.result,
            code: probe.result_code,
            details: probe.details,
            created_at: probe.created_at,
            started_at: probe.started_at,
            completed_at: probe.completed_at
          }
        end
      end
    end
  end
end
