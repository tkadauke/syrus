module Permissions
  class CoworkerDefaultPolicy
    class DefaultReason
      class Restricted < DefaultReason
        def call
          blocking = (descriptor.effects - SAFE_EFFECTS).first
          blocking = nil if blocking == :internal_write && descriptor.benign_internal
          return UNSAFE_EFFECT_REASONS.fetch(blocking) if blocking
          return "#{descriptor.risk} risk" unless descriptor.risk == :low

          allowable ? "explicit #{policy} default stricter than classification" : "not provably benign"
        end
      end
    end
  end
end
