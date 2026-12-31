module Monitors
  class WorkTarget
    def self.target_type = "failure"

    def self.resolve_many(type:, ids:, repositories:, user:, delegated:)
      return unless type == target_type && Monitors.enabled?

      failures = Failure.where(id: ids).preload(monitor: :target).to_a
      repo_ids = failures.map { |failure| failure.monitor.target.repository_id }.compact.uniq
      allowed = repositories.where(id: repo_ids).pluck(:id).to_set
      failures.each_with_object({}) do |failure, results|
        monitor = failure.monitor
        repo_id = monitor.target.repository_id
        next unless repo_id ? allowed.include?(repo_id) : !delegated

        outcome = I18n.t("monitors.alerts.outcomes.#{failure.outcome_code}", default: failure.outcome_code)
        results[failure.id.to_s] = { title: "##{failure.id} · #{monitor.name} · #{failure.step_id} · #{outcome}",
          path: "/monitors/#{monitor.id}#failure-#{failure.id}",
          repository_id: repo_id, recovered_at: failure.closed_at&.iso8601 }
      end
    end
  end
end
