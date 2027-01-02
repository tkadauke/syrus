module Actions
  module Providers
    class Administration
      KEY = "administration"
      GLOBAL = %w[clear_github_cache restart reap_stale_runs probe_provider start_polling file_job
                  edit_settings clear_secret edit_features environment_policy retention_policy
                  register_app sync_installations diagnose_installation refresh_installation
                  invite_user discover_tasks].freeze

      def self.discover(context)
        return {} unless context.user.admin? && !context.cancelled?

        config = AppSetting.current
        rows = GLOBAL.index_with(true)
        rows[config.polling_paused? ? "resume_polling" : "pause_polling"] = true
        rows[config.runs_paused? ? "resume_runs" : "pause_runs"] = true
        rows[config.permissions_enforced? ? "disable_permissions" : "enable_permissions"] = true
        rows["report_issue"] = context.user.github_token.present? || I18n.t("admin_operations.token_required")
        unless AppSetting.clearable_secrets.keys.any? { |key| config.public_send(key).present? }
          rows["clear_secret"] = I18n.t("admin_operations.no_secret")
        end
        unless AppSetting.github_app_registered?
          %w[sync_installations refresh_installation].each { |key| rows[key] = I18n.t("admin_operations.register_first") }
        end
        AdminTargets::BY_COMMAND.each do |key, target|
          current = context.current
          rows[key] = if current && current[:type] == target.type
            record = target.relation.call.find_by(id: current[:id])
            (record && record.id.to_s == current[:id] && target.eligible.call(record) &&
              target.revision(record) == current[:revision]) || I18n.t("admin_operations.unavailable")
          else
            true
          end
        end
        rows["download_archive"] = I18n.t("admin_operations.no_archive") unless RetentionArchive.joins(:archive_file_attachment).exists?
        rows
      end

      def self.lookup(key, query, context)
        return [] unless context.user.admin? && !context.cancelled?
        if key == "file_job"
          return AdminTargets::EVENTS.flat_map { |source| source.search(query, context) }.sort_by { |row| -row[:id].to_i }
        end
        AdminTargets::BY_COMMAND[key]&.search(query, context) || []
      end
    end
  end
end
