require "forwardable"

module Syrus
  module Host
    # Run queries. Dispatch, lifecycle transitions, and persistence are not
    # promised.
    module Runs
      extend SingleForwardable

      def_delegators "::Run", :where, :joins, :find

      # How long a running Run may go without a heartbeat before it is stale.
      def self.stale_heartbeat_threshold = ::Run::STALE_HEARTBEAT_THRESHOLD
    end
  end
end
