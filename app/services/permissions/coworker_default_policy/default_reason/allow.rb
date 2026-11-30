module Permissions
  class CoworkerDefaultPolicy
    class DefaultReason
      class Allow < DefaultReason
        def call
          return BENIGN_REASONS.fetch(descriptor.benign_internal) if descriptor.benign_internal

          "only #{descriptor.effects.join('/')} at #{descriptor.risk} risk"
        end
      end
    end
  end
end
