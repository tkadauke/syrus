module Api
  module V1
    module App
      class MemoryBackupsController < Syrus::Host::AppController
        PREVIEW_TTL = 30.minutes

        def show
          return unsupported(:backup_export) unless Syrus::Host::Memory.capability_available?(:backup_export)

          output = StringIO.new
          result = Syrus::Host::Memory.backup_export(user: Syrus::Host::Current.user, output:)
          send_data output.string, filename: "syrus-memory-backup-#{Date.current}.jsonl",
            type: "application/x-ndjson", disposition: "attachment",
            headers: { "X-Memory-Record-Count" => result.record_count.to_s }
        end

        def preview
          return unsupported(:backup_import) unless Syrus::Host::Memory.capability_available?(:backup_import)
          return render_error("validation_failed", "Choose a backup file.", status: :unprocessable_content) unless params[:backup]

          bytes = params[:backup].read
          validation = Syrus::Host::Memory.backup_validate(source: StringIO.new(bytes))
          policy = conflict_policy
          dry_run = Syrus::Host::Memory.backup_dry_run_import(
            user: Syrus::Host::Current.user, source: StringIO.new(bytes), conflict_policy: policy
          )
          token = verifier.generate({ user_id: Syrus::Host::Current.user.id,
            bytes: Base64.strict_encode64(bytes), conflict_policy: policy }, expires_in: PREVIEW_TTL)
          render json: payload(validation:, result: dry_run).merge(preview_token: token)
        rescue Syrus::MemoryBackup::Error, ArgumentError => error
          render_error("invalid_backup", error.message, status: :unprocessable_content)
        end

        def create
          cached = verifier.verify(params[:preview_token].to_s).symbolize_keys
          cached = nil unless cached[:user_id] == Syrus::Host::Current.user.id
          return render_error("preview_expired", "Preview expired. Validate the backup again.", status: :unprocessable_content) unless cached

          result = Syrus::Host::Memory.backup_import(user: Syrus::Host::Current.user,
            source: StringIO.new(Base64.strict_decode64(cached.fetch(:bytes))), conflict_policy: cached.fetch(:conflict_policy))
          render json: payload(result:)
        rescue ActiveSupport::MessageVerifier::InvalidSignature
          render_error("preview_expired", "Preview expired. Validate the backup again.", status: :unprocessable_content)
        end

        private

        def conflict_policy
          value = params[:conflict_policy].presence || "skip"
          raise ArgumentError, "unsupported conflict policy #{value.inspect}" unless Syrus::MemoryBackup::CONFLICT_POLICIES.include?(value.to_sym)
          value.to_sym
        end

        def verifier = Rails.application.message_verifier("memory-backup-preview")

        def payload(result:, validation: nil)
          { provider: Syrus::Host::Memory.provider, validation: validation&.to_h,
            dry_run: result.dry_run, counts: result.counts, transformations: result.transformed,
            conflicts: result.conflicted, failures: result.failed }
        end

        def unsupported(operation)
          provider = Syrus::Host::Memory.provider
          render_error("unsupported", "#{provider&.fetch(:name, 'The configured memory provider')} does not support #{operation.to_s.humanize.downcase}.", status: :not_implemented)
        end
      end
    end
  end
end
