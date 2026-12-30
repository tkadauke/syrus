# Inject contention or outages at the database boundary after validation.
# All unrelated writes proceed normally.
module Achievements::UnlockWrites
  def before_next_unlock_insert(&action)
    before_unlock_insert do
      pending, action = action, nil
      pending&.call
    end
  end

  def before_unlock_insert
    connection = Achievements::Unlock.connection
    allow(connection).to receive(:insert).and_wrap_original do |insert, statement, *args, **kwargs|
      yield if connection.to_sql(statement).include?(Achievements::Unlock.table_name)
      insert.call(statement, *args, **kwargs)
    end
  end
end
