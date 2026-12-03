module Api
  module V1
    module App
      class MemoryBackupsController < Syrus::Host::AppController
        PREVIEW_TTL = 30.minutes
        PREVIEW_CACHE_PREFIX = "agent-memory:backup-preview".freeze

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
          return render_error("validation_failed", I18n.t("server.agent_memory.memory_backups.choose_file"),
            status: :unprocessable_content) unless params[:backup]

          bytes = read_bounded_upload(params[:backup])
          validation = Syrus::Host::Memory.backup_validate(source: StringIO.new(bytes))
          policy = conflict_policy
          dry_run = Syrus::Host::Memory.backup_dry_run_import(
            user: Syrus::Host::Current.user, source: StringIO.new(bytes), conflict_policy: policy
          )
          preview_id = SecureRandom.hex(32)
          stored = Rails.cache.write(preview_cache_key(preview_id), bytes, expires_in: PREVIEW_TTL)
          raise "Could not retain memory backup preview" unless stored

          token = verifier.generate({ user_id: Syrus::Host::Current.user.id,
            preview_id:, conflict_policy: policy }, expires_in: PREVIEW_TTL)
          render json: payload(validation:, result: dry_run).merge(preview_token: token)
        rescue Syrus::MemoryBackup::Error, ArgumentError => error
          render_error("invalid_backup", error.message, status: :unprocessable_content)
        end

        def create
          return unsupported(:backup_import) unless Syrus::Host::Memory.capability_available?(:backup_import)

          cached = verifier.verify(params[:preview_token].to_s).symbolize_keys
          cached = nil unless cached[:user_id] == Syrus::Host::Current.user.id
          return render_preview_expired unless cached

          bytes = Rails.cache.read(preview_cache_key(cached.fetch(:preview_id)))
          return render_preview_expired unless bytes

          result = Syrus::Host::Memory.backup_import(user: Syrus::Host::Current.user,
            source: StringIO.new(bytes), conflict_policy: cached.fetch(:conflict_policy))
          Rails.cache.delete(preview_cache_key(cached.fetch(:preview_id)))
          render json: payload(result:)
        rescue ActiveSupport::MessageVerifier::InvalidSignature
          render_preview_expired
        end

        private

        def conflict_policy
          value = params[:conflict_policy].presence || "skip"
          raise ArgumentError, "unsupported conflict policy #{value.inspect}" unless Syrus::MemoryBackup::CONFLICT_POLICIES.include?(value.to_sym)
          value.to_sym
        end

        def verifier = Rails.application.message_verifier("memory-backup-preview")

        def preview_cache_key(preview_id)
          "#{PREVIEW_CACHE_PREFIX}:#{preview_id}"
        end

        def read_bounded_upload(upload)
          limit = Syrus::MemoryBackup::DEFAULT_MAX_BYTES
          raise Syrus::MemoryBackup::LimitExceeded, "backup exceeds #{limit} bytes" if upload.size.to_i > limit

          bytes = upload.read(limit + 1)
          raise Syrus::MemoryBackup::LimitExceeded, "backup exceeds #{limit} bytes" if bytes.bytesize > limit

          bytes
        end

        def payload(result:, validation: nil)
          { provider: Syrus::Host::Memory.provider, validation: validation&.to_h,
            dry_run: result.dry_run, counts: result.counts, transformations: result.transformed,
            conflicts: result.conflicted, failures: result.failed }
        end

        def unsupported(operation)
          provider = Syrus::Host::Memory.provider
          render_error("unsupported", I18n.t("server.agent_memory.memory_backups.unsupported",
            provider: provider&.fetch(:name, I18n.t("server.agent_memory.memory_backups.configured_provider")),
            operation: I18n.t("server.agent_memory.memory_backups.operations.#{operation}")), status: :not_implemented)
        end

        def render_preview_expired
          render_error("preview_expired", I18n.t("server.agent_memory.memory_backups.preview_expired"),
            status: :unprocessable_content)
        end
      end
    end
  end
end
