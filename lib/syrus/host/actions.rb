require "syrus/host"

module Syrus
  module Host
    # Providers declare KEY and implement .discover(context) and optionally
    # .lookup(command, query, context). Only owner endpoints perform writes.
    module Actions
      class Stale < StandardError; end

      def self.with_targets!(provider:, command:, account:, targets:, type:, scope:, eligible:, revision:, &operation)
        ::Actions::Mutation.new(provider, command, account).apply!(
          targets, type:, scope:, eligible:, revision:, &operation
        )
      end
    end

    api(Actions, since: "0.1.16",
      summary: "Guards owner workflow mutations against stale or unauthorized action targets.",
      members: %w[with_targets!])
  end
end
