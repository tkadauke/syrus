require "forwardable"

module Syrus
  module Host
    # Step queries. Dispatch, lifecycle transitions, and persistence are not promised.
    module Steps
      extend SingleForwardable

      def_delegators "::Step", :where, :joins
    end
  end
end
