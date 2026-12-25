# A provider refusing the model it was asked for, on an account that
# is otherwise healthy.
#
# This is a permanent fault, not a transient one, and that distinction is the
# whole reason it needs its own classification. ProviderCircuitBreaker only
# counts a failure as a signal when it looks transient (overloaded, timed out,
# service unavailable), so a provider that will reject every single request
# until its configuration changes produced no signal at all: no circuit, no
# availability evidence, and therefore no failover to the next routing
# candidate. Every run kept hitting the same wall at full speed.
#
# Only the provider adapter names this, from the provider's own structured
# error code (model_not_found, unsupported_model, ...); it is never inferred
# from message text.
#
# Retrying that is pointless; routing to a different provider is not. Treat it
# the same way an expired credential is treated -- see ProviderAuthFailure,
# which this deliberately mirrors.
class ProviderModelUnsupported
  OUTCOME = "provider_model_unsupported".freeze
  CLASSIFICATION = "provider_model_unsupported".freeze
end
