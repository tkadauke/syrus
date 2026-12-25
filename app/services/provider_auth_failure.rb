# A provider rejecting Syrus's credentials. Only the provider adapter names
# this, from the provider's own structured error (an HTTP 401 status or an
# authentication error code); it is never inferred from output text, so a
# "401 Unauthorized" an agent's tool printed cannot read as Syrus's provider
# credentials expiring.
class ProviderAuthFailure
  OUTCOME = "provider_auth_expired".freeze
  CLASSIFICATION = "provider_auth_expired".freeze
end
