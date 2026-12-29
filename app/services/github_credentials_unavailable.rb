# Preserve the argument error contract for callers that cannot proceed
# without a token, while allowing preflights to distinguish missing access.
class GithubCredentialsUnavailable < ArgumentError
end
