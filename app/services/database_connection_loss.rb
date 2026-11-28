# The worker lost its own link to the Syrus database: the server went away or
# the connection dropped mid-query (a restart killing the process mid-query, a
# network drop, a database failover), or a new connection could not be opened.
# That is the worker's infrastructure failing, never the step's work.
#
# Shared by RunJob, which decides from the live exception whether the Run had
# even been claimed, and RunFailureClassifier, which decides afterwards from
# the recorded diagnostic. Both must agree, or a Run the worker could not
# finish is charged to the step as a timeout or an application error.
module DatabaseConnectionLoss
  # A connection that was open and went away under the worker.
  LOST_ERROR_CLASS_NAMES = %w[ActiveRecord::ConnectionFailed].freeze
  # Also a worker that cannot open one. ConnectionTimeoutError (pool
  # exhaustion) subclasses ConnectionNotEstablished but is contention, not
  # loss; classes are compared by name, so it is excluded.
  UNREACHABLE_ERROR_CLASS_NAMES = (LOST_ERROR_CLASS_NAMES + %w[ActiveRecord::ConnectionNotEstablished]).freeze

  # What the MySQL client says when the connection went away under it. Only
  # read from an ActiveRecord or Mysql2 exception's own message, never from
  # step output: a grader's test suite losing *its* test database is a grader
  # failure.
  LOST_MESSAGE = /Lost connection to (?:MySQL )?server|MySQL server has gone away|server has gone away/i

  module_function

  # The live exception (or one it wraps) says the worker cannot reach the
  # database. Used before a Run is claimed, where nothing has run yet and the
  # only safe answer is to deliver the Run again.
  def unreachable?(exception)
    chain(exception).any? do |error|
      error.class.name.in?(UNREACHABLE_ERROR_CLASS_NAMES) || lost?(error.class.name, error.message)
    end
  end

  # A recorded (or live) error says the connection dropped mid-run.
  def lost?(error_class, error_message)
    class_name = error_class.to_s
    return true if class_name.in?(LOST_ERROR_CLASS_NAMES)
    return false unless class_name.start_with?("ActiveRecord::", "Mysql2::")

    error_message.to_s.match?(LOST_MESSAGE)
  end

  def lost_exception?(exception)
    chain(exception).any? { |error| lost?(error.class.name, error.message) }
  end

  def chain(exception)
    errors = []
    while exception && errors.size < 5 && !errors.include?(exception)
      errors << exception
      exception = exception.cause
    end
    errors
  end
end
