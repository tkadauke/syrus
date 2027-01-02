module Monitors
  # Ordinary page requests retain their existing contract. Requests from a
  # prepared action must also match the actor, revision and exact owner route.
  module ActionGuard
    extend ActiveSupport::Concern

    included do
      around_action :check_monitor_action, if: -> { request.request_parameters.key?("monitor_action") }
      rescue_from(Syrus::Host::Actions::Stale) do
        render_error("stale_action", I18n.t("monitors.actions.stale"), status: :conflict)
      end
    end

    PATHS = {
      "run_now" => "%{monitor_id}/run_now",
      "disable_monitor" => "%{monitor_id}/disable",
      "enable_monitor" => "%{monitor_id}/enable",
      "disable_step" => "%{monitor_id}/steps/%{child}/disable",
      "enable_step" => "%{monitor_id}/steps/%{child}/enable",
      "repeat_run" => "runs/%{child}/run_again",
      "approve_version" => "%{monitor_id}/versions/%{child}/approve",
      "reject_version" => "%{monitor_id}/versions/%{child}/reject",
      "acknowledge" => "%{monitor_id}/failures/%{child}/acknowledge",
      "investigate" => "%{monitor_id}/failures/%{child}/investigate",
      "accept_investigation" => "%{monitor_id}/failures/%{child}/investigation/accept",
      "reject_investigation" => "%{monitor_id}/failures/%{child}/investigation/reject",
      "deploy" => "targets/%{target_id}/deploys",
      "edit_monitor" => "%{monitor_id}",
      "edit_module" => "modules/%{child}",
      "edit_template" => "templates/%{template_id}",
      "edit_target" => "targets/%{target_id}",
      "new_module" => "modules",
      "new_template" => "templates",
      "new_target" => "targets",
      "dry_run" => "dry_run"
    }.freeze

    private

    def action_user = Syrus::Host::Current.user

    def check_monitor_action
      payload = request.request_parameters["monitor_action"]
      ActionProvider.checked(action_user, payload) do |choice|
        key = payload["key"]
        path = PATHS.fetch(key) { raise ActionProvider::Stale }
        namespace = key == "deploy" ? "admin" : "app"
        raise ActionProvider::Stale unless request.path == "/api/v1/#{namespace}/monitors/#{format(path, choice)}"
        if key == "dry_run"
          raise ActionProvider::Stale unless request.request_parameters["target_id"] == choice[:target_id]
        end

        if %w[new_target edit_target].include?(key) && (repository_id = request.request_parameters["repository_id"])
          allowed = Syrus::Host::Repositories.writable_by(action_user).active
          raise ActionProvider::Stale unless repository_id.is_a?(Integer) && allowed.exists?(id: repository_id)
        end

        yield
        raise ActiveRecord::Rollback unless response.successful?

        # A launch or held change may create only a child record. Consume
        # the prepared revision even when the current definition didn't move.
        if %w[run_now repeat_run disable_monitor disable_step edit_monitor].include?(key)
          Monitor.find(choice[:monitor_id]).touch
        end
      end
    end
  end
end
