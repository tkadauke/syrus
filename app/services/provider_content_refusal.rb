# A provider declining to work on this particular content -- a safety-filter
# refusal -- as opposed to a provider fault. Only a provider adapter names
# this, from the provider's own structured error code.
#
# It arrives as a failed turn, which reads as transient, so without a typed
# outcome the step would be resumed in the same provider session and refused
# identically each time. The refusal is about the content and that provider,
# not the provider's health: the same provider keeps serving other Jobs, so
# this must not mark it unavailable (contrast ProviderModelUnsupported). The
# cure is to run the step again on a different provider, in a fresh session.
class ProviderContentRefusal
  OUTCOME = "provider_content_refused".freeze
  CLASSIFICATION = "provider_content_refused".freeze
end
