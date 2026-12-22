# Which database failures are worth retrying, decided from exception classes
# and vendor error numbers (walking the cause chain, since ActiveRecord wraps
# the driver's exception), never from message text.
module TransientDatabaseError
  # MySQL: ER_OUT_OF_SORTMEMORY, surfaced as a generic StatementInvalid.
  SORT_MEMORY_ERROR_NUMBER = 1038

  module_function

  # A lock wait, deadlock or busy database: another writer held what this one
  # needed. Includes SQLite's busy exception, which dev/test and the local
  # search database raise instead of a lock wait.
  def lock_contention?(error)
    chain(error).any? do |candidate|
      candidate.is_a?(ActiveRecord::LockWaitTimeout) ||
        candidate.is_a?(ActiveRecord::Deadlocked) ||
        (defined?(SQLite3::BusyException) && candidate.is_a?(SQLite3::BusyException))
    end
  end

  def statement_timeout?(error)
    chain(error).any? { |candidate| candidate.is_a?(ActiveRecord::StatementTimeout) }
  end

  def sort_memory_exhausted?(error)
    chain(error).any? do |candidate|
      defined?(Mysql2::Error) && candidate.is_a?(Mysql2::Error) && candidate.error_number == SORT_MEMORY_ERROR_NUMBER
    end
  end

  def chain(error)
    errors = []
    while error && !errors.include?(error)
      errors << error
      error = error.cause
    end
    errors
  end
end
