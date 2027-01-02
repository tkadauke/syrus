module ActionLookupQueries
  def lookup_queries(command)
    count = 0
    callback = lambda do |*, payload|
      count += 1 if !payload[:cached] && payload[:name] != "SCHEMA" && payload[:sql].match?(/\ASELECT/i)
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { rows(command) }
    count
  end
end
