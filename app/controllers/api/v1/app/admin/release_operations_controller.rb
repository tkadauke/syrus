module Api
  module V1
    module App
      module Admin
        class ReleaseOperationsController < BaseController
          Provider = ::Actions::Providers::Releases
          before_action :verify_operator
          around_action :with_target, except: %i[review publish_worker]

          rescue_from Provider::Stale, MacosWorkerRelease::AlreadyPublished do
            render_error("stale_target", I18n.t("api.release_actions.stale"), status: :conflict)
          end
          rescue_from ArgumentError, PluginInstaller::Error, RuntimeImages::Error, RuntimeImages::BaseReleases::Refused,
            MacosWorkerRelease::DigestMismatch, ActiveRecord::RecordInvalid do |error|
            render_error("release_refused", error.message, status: :unprocessable_content)
          end

          def review
            record, choice = @provider.resolve!(params.require(:command), identity)
            render json: { label: choice&.fetch(:label), name: record.try(:name), desired: @provider.desired }
          end

          def stage_removal
            installer.stage_remove!(@target.plugin_name)
            render json: { ok: true }, status: :created
          end

          def stage_release
            installer.stage_stored!(@target)
            render json: { ok: true }, status: :created
          end

          def discard_changes
            @target.update!(status: "superseded")
            head :no_content
          end

          def cancel_build
            RuntimeImages::Builds::Orchestrator.new.cancel(@target, reason: "Canceled by #{actor}", actor:)
            render json: { ok: true }, status: :accepted
          end

          def publish_worker
            artifact = params.require(:artifact)
            raise Provider::Stale unless artifact.is_a?(ActionDispatch::Http::UploadedFile)

            MacosWorkerRelease.store!(io: artifact, git_sha: params.require(:git_sha), create_only: true,
              sha256: params.require(:artifact_sha256),
              signature: params.require(:artifact_signature), artifact_name: artifact.original_filename, version: params[:version])
            render json: { ok: true }, status: :created
          end

          def activate
            MacosWorkerRelease.activate!(git_sha: @target.metadata.fetch("git_sha"),
              base_url: MacosWorkerRelease.public_base_url(fallback: request.base_url))
            head :no_content
          end

          def advance
            raise Provider::Stale unless params[:desired] == @provider.desired

            render json: MacosWorkerRollout.advance!.as_json.slice(:state, :message)
          end

          def drain
            render json: MacosWorkerRollout.drain!(hostname: @target.hostname).as_json.slice(:state, :message)
          end

          def clear_rollout
            render json: MacosWorkerRollout.clear!(**drain_identity).as_json.slice(:state, :message)
          end

          def force_terminate
            render json: MacosWorkerRollout.force_terminate!(**drain_identity).as_json.slice(:state, :message)
          end

          def promote
            bases.promote!(@target, actor:)
            head :no_content
          end

          def rollback
            bases.rollback!(platform: @target.platform, to: @target, actor:)
            head :no_content
          end

          def revoke
            bases.revoke!(@target, reason: params.require(:reason), severity: params.require(:severity), actor:)
            head :no_content
          end

          def support
            deadline = Time.iso8601(params[:supported_until]) if params[:supported_until].present?
            bases.set_support_deadline!(@target, until_time: deadline, actor:)
            head :no_content
          end

          private

          def verify_operator
            raise Provider::Stale unless Current.user.reload.admin? && Current.user.id.to_s == params[:account].to_s &&
              !Current.delegated_repository_ids && ::Actions::Catalog.owner("core.releases") == Provider

            @provider = Provider.new
          end

          def identity
            return unless params.key?(:target)

            ::Actions::Catalog.identity(params.expect(target: %i[type id revision]).to_h) || raise(Provider::Stale)
          end

          def with_target
            ApplicationRecord.transaction do
              if %w[force_terminate advance drain].include?(action_name)
                release = AppSetting.current.lock!.macos_worker_desired_release.to_h
                raise Provider::Stale unless release["git_sha"].present? && release["git_sha"] == @provider.desired
              end
              @target, = @provider.resolve!(action_name.camelize(:lower), identity, lock: true)
              yield
            end
          end

          def drain_identity
            @target.worker_storage_key.present? ? { worker_storage_key: @target.worker_storage_key } : { hostname: @target.hostname }
          end

          def actor = "user:#{Current.user.id}"
          def bases = RuntimeImages::BaseReleases.new
          def installer = PluginInstaller.new(actor: Current.user)
        end
      end
    end
  end
end
