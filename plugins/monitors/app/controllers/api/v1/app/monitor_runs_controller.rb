module Api
  module V1
    module App
        # The run inspector: one run with its step results and evidence, a
        # run-again action and the artifact download.
        class MonitorRunsController < Syrus::Host::AppController
          before_action :require_monitors_enabled
          include ::Monitors::ActionGuard
          before_action :find_run

          # Content types a browser may show inline. Everything else is sent as
          # an attachment so stored response bodies are never rendered.
          INLINE_IMAGE_TYPES = %w[image/png image/jpeg image/webp].freeze

          def show
            render json: ::Monitors::RunInspection.new(@run).call
          end

          # Queues another run of the same monitor and version.
          def run_again
            monitor = @run.monitor
            return refuse(::Monitors::Refusal.new(:run_again_unavailable), :unprocessable_content) if monitor.nil?

            version = @run.monitor_version&.usable_as_current? ? @run.monitor_version : nil
            result = ::Monitors::RunLauncher.new.call(monitor, trigger: "manual", version: version)
            return refuse(result.refusals.first, :conflict) unless result.ok?

            render json: { run: ::Monitors::RunSummary.call(result.value.run) }, status: :created
          end

          def artifact
            artifact = ::Monitors::Artifact.joins(:step_result).where(monitors_step_results: { run_id: @run.id }).find_by(id: params[:id])
            return render_error("not_found", I18n.t("monitors.api.artifact_not_found"), status: :not_found) unless artifact

            send_artifact(artifact)
          end

          private

          def find_run
            @run = ::Monitors::Run.includes(:monitor_version, monitor: :target).find_by(id: params[:run_id] || params[:id])
            render_error("not_found", ::Monitors::Refusal.new(:run_not_found).message, status: :not_found) unless @run
          end

          def refuse(refusal, status)
            render_error(refusal.code.to_s, refusal.message, status: status)
          end

          def send_artifact(artifact)
            kind = ::Monitors::ArtifactKinds.fetch(artifact.kind)
            data = kind.binary ? artifact.payload_blob : artifact.content.to_s
            inline = kind.binary && INLINE_IMAGE_TYPES.include?(artifact.content_type)
            type = inline ? artifact.content_type : (kind.binary ? "application/octet-stream" : "text/plain; charset=utf-8")
            response.set_header("X-Content-Type-Options", "nosniff")
            send_data data, type: type, disposition: inline ? "inline" : "attachment", filename: "#{artifact.kind}-#{artifact.id}"
          end

          def require_monitors_enabled
            return if ::Monitors.enabled?

            render_error("not_found", I18n.t("monitors.api.plugin_disabled"), status: :not_found)
          end
        end
    end
  end
end
