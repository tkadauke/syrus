# A provider rejecting Syrus's credentials. Only a provider adapter names
# this, from the provider's own structured error (an HTTP 401, an
# authentication error type or code); it is never inferred from output text,
# because an agent's own tool output can print any "401 Unauthorized".
class ProviderAuthFailure
  OUTCOME = "provider_auth_expired".freeze
  CLASSIFICATION = "provider_auth_expired".freeze
end
