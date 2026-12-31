module ScheduleWriteFailure
  # Fail the first database update only. Failure accounting and retries
  # must use the real persistence path once the outage has cleared.
  def with_failed_update(model)
    failed = false
    fault = lambda do |*, payload|
      next if failed || !payload[:sql].match?(/UPDATE ["`]?#{model.table_name}\b/i)

      failed = true
      raise ActiveRecord::StatementInvalid, "schedule write unavailable"
    end
    ActiveSupport::Notifications.subscribed(fault, "sql.active_record") { yield }
  end
end
