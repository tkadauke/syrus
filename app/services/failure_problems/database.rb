module FailureProblems
  # Classifies an ActiveRecord::StatementInvalid from the vendor error number
  # its own driver exception carries, never from its message. An agent's SQLite
  # spec prints "no such table:" too; that is a failure in the code under test,
  # whereas a Mysql2 1146/1054 raised in Syrus's own process is a Run still on
  # the previous release seeing a freshly migrated schema.
  module Database
    extend FailureProblems::SourceParser
    module_function

    SCHEMA_SKEW_ERRORS = [ 1146, 1054 ].freeze # ER_NO_SUCH_TABLE, ER_BAD_FIELD_ERROR
    CAPACITY_ERRORS = [ 1114, 1021 ].freeze # ER_RECORD_FILE_FULL, ER_DISK_FULL

    def for(error)
      number = error_number(error)
      return nil if number.nil?

      if SCHEMA_SKEW_ERRORS.include?(number)
        FailureProblems.declare(:schema_version_skew, { error_number: number })
      elsif CAPACITY_ERRORS.include?(number)
        FailureProblems.declare(:database_capacity, { error_number: number })
      end
    end

    # The driver exception's own number: Mysql2::Error#error_number on the
    # StatementInvalid's cause.
    def error_number(error)
      driver = error.cause
      return nil unless driver.respond_to?(:error_number)

      driver.error_number.to_i
    end
  end
end
