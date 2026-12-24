module Probes
  # The primary database answers a trivial query.
  class DbHealth < Base
    probe_name :db_health

    def call(**)
      ActiveRecord::Base.connection.select_value("SELECT 1")
      passed
    rescue ActiveRecord::ActiveRecordError => e
      failed(:db_unreachable, evidence: { error_class: e.class.name })
    end
  end
end
