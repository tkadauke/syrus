module Api
  module V1
    module Admin
      class ProviderProbesController < BaseController
        def create
          probe = current_api_user.provider_probes.create!(create_params)
          ProviderProbeJob.enqueue(probe)
          render json: { v: 1, provider_probe: payload(probe) }, status: :accepted
        rescue ActiveRecord::RecordInvalid => error
          render_error("invalid_provider_probe", I18n.t("api.admin.provider_probes.invalid"), status: :unprocessable_content)
        end

        def show
          probe = current_api_user.provider_probes.find(params[:id])
          render json: { v: 1, provider_probe: payload(probe) }
        end

        private

        def create_params
          params.require(:provider_probe).permit(:provider, :worker_os)
        end

        def payload(probe)
          {
            id: probe.id, provider: probe.provider, worker_os: probe.worker_os, state: probe.state,
            result: probe.result_code,
            provider_error: probe.provider_error_code.present? ? { code: probe.provider_error_code } : nil,
            details: probe.details
          }.compact
        end
      end
    end
  end
end
