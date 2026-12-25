# A provider rejecting the credentials Syrus holds for it. Only the provider
# adapter names this, from the provider's own structured error (an
# authentication error code or a 401 status); it is never inferred from text,
# so an auth-like string in an agent's tool output cannot read as Syrus's
# provider credentials expiring.
class ProviderAuthFailure
  OUTCOME = "provider_auth_expired".freeze
  CLASSIFICATION = "provider_auth_expired".freeze
end
