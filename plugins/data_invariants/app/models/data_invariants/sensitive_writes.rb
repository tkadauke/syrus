module DataInvariants
  # Model inspection filters do not cover SQL binds, and adapters can inline
  # literals in both debug logs and slow-query samples. Scope suppression to
  # the current execution while writing sensitive columns.
  module SensitiveWrites
    extend ActiveSupport::Concern

    included do
      self.filter_attributes += self::SENSITIVE_COLUMNS
      around_save :without_sql_logging, if: -> { self.class::SENSITIVE_COLUMNS.any? { |name| will_save_change_to_attribute?(name) } }
    end

    private

    def without_sql_logging
      Syrus::Host::PerformanceLogging.suppress do
        logger = ActiveRecord::Base.logger
        if logger&.debug?
          logger.log_at(Logger::INFO) { yield }
        else
          yield
        end
      end
    end
  end
end
