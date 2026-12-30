module Monitors
  class WorkTarget
    def self.target_type = "failure"

    def self.resolve(type:, id:, repositories:, user:, delegated:)
      return unless type == target_type && Monitors.enabled?

      failure = Failure.find_by(id: id)
      return unless failure

      monitor = failure.monitor
      repo_id = monitor.target.repository_id
      return unless repo_id ? repositories.exists?(id: repo_id) : !delegated

      { title: "#{monitor.name} · #{failure.step_id}", path: "/monitors/#{monitor.id}#failure-#{id}",
        repository_id: repo_id, recovered_at: failure.closed_at&.iso8601 }
    end
  end
end
