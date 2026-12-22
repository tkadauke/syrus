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

  # MySQL client error numbers for a connection that went away under the
  # worker: CR_SERVER_GONE_ERROR (2006, "server has gone away") and
  # CR_SERVER_LOST (2013, "lost connection during query"). Read from
  # Mysql2::Error#error_number, never from a message.
  LOST_ERROR_NUMBERS = [ 2006, 2013 ].freeze
  # Key under which CaptureRunDiagnostic records the vendor number in the
  # diagnostic's problem evidence, since only class and message are otherwise
  # stored and the live exception is gone by the time a Run is classified.
  ERROR_NUMBER_EVIDENCE_KEY = "database_error_number".freeze

  module_function

  # The live exception (or one it wraps) says the worker cannot reach the
  # database. Used before a Run is claimed, where nothing has run yet and the
  # only safe answer is to deliver the Run again.
  def unreachable?(exception)
    chain(exception).any? do |error|
      error.class.name.in?(UNREACHABLE_ERROR_CLASS_NAMES) || lost_error_number?(vendor_error_number(error))
    end
  end

  # A recorded error says the connection dropped mid-run: its class, or the
  # vendor error number captured with the diagnostic. Diagnostics recorded
  # before the number was captured are still read by class; Rails already
  # translates 2006 and 2013 into ActiveRecord::ConnectionFailed.
  def lost?(error_class, error_number = nil)
    error_class.to_s.in?(LOST_ERROR_CLASS_NAMES) || lost_error_number?(error_number)
  end

  def lost_exception?(exception)
    chain(exception).any? { |error| lost?(error.class.name, vendor_error_number(error)) }
  end

  # The Mysql2 error number found on the exception or anything it wraps, for
  # recording alongside a diagnostic.
  def error_number_for(exception)
    chain(exception).filter_map { |error| vendor_error_number(error) }.first
  end

  def lost_error_number?(number)
    number.to_i.in?(LOST_ERROR_NUMBERS)
  end

  def vendor_error_number(error)
    error.error_number if defined?(Mysql2::Error) && error.is_a?(Mysql2::Error)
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
