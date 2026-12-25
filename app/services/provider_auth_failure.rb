# Names the outcome a run records when the provider's credentials are rejected.
# Adapters report it from the provider's structured error (a 401 status or an
# authentication error code); no text is matched here.
class ProviderAuthFailure
  OUTCOME = "provider_auth_expired".freeze
  CLASSIFICATION = "provider_auth_expired".freeze
end
