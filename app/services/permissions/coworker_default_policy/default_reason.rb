module Permissions
  class CoworkerDefaultPolicy
    class DefaultReason
      def self.for(policy)
        {
          allow: Allow,
          ask: Restricted,
          deny: Restricted
        }.fetch(policy.to_sym, Restricted)
      end

      def initialize(descriptor:, policy:, allowable:)
        @descriptor = descriptor
        @policy = policy
        @allowable = allowable
      end

      private

      attr_reader :descriptor, :policy, :allowable
    end
  end
end
