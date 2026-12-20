module Achievements
  # Records human action provenance separately from later outcome events. This
  # is deliberately plugin-owned and event-driven; it never infers an actor
  # from a viewer, owner, or closing user.
  module EventTracking
    KEYS = {
      "job.feedback_created" => [ "feedback", :job_id ],
      "job.retry_requested" => [ "retry", :job_id ],
      "job.reopened" => [ "retry", :job_id ],
      "job.approved" => [ "approval", :job_id ],
      "scheduled_task.created" => [ "recurring_task", :task_id ]
    }.freeze

    def self.record(event)
      key, id_key = KEYS[event.name]
      user_id = event.name == "job.approved" ? event[:approved_by_user_id] : event[:user_id]
      return unless key && user_id.present?
      return if event.name == "scheduled_task.created" && (event[:recurring] != true || event[:system] == true)
      return if event.name.in?(%w[job.retry_requested job.reopened]) && event[:failed] != true

      Progress.mark!(key:, owner_key: "user:#{user_id}", event_key: event[id_key])
    end
  end
end
