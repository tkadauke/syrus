module FailureProblems
  # Classifies one failed GitHub API call from Octokit's own error class and
  # HTTP status -- the structure Octokit::Error.from_response already parsed.
  #
  # Kept apart from provider_transient on purpose: that code feeds the agent
  # provider circuit breaker, and a GitHub outage says nothing about whether
  # Claude or Codex is healthy.
  module GithubApi
    extend FailureProblems::SourceParser
    module_function

    # Raised for 5xx by Octokit::Error.from_response. 504 (and any other 5xx
    # without a dedicated class) arrives as the bare Octokit::ServerError.
    def for(error)
      status = response_status(error)
      base = { http_status: status, error_class: error.class.name }

      return FailureProblems.declare(:github_api_rate_limited, base) if rate_limited?(error, status)
      return FailureProblems.declare(:github_api_transient, base) if server_error?(error, status)
      return FailureProblems.declare(:github_api_rejected, base) if client_error?(error, status)

      nil
    end

    # A request to GitHub that never got a response: the connection could not
    # be opened, was reset, or timed out. Octokit lets Faraday's exception
    # escape as-is, so it carries no status -- only a message naming the
    # host. Transient for GitHub hosts; any other host makes no claim.
    CONNECTION_ERRORS = [ Faraday::ConnectionFailed, Faraday::TimeoutError, Faraday::SSLError ].freeze

    def for_connection(error)
      return nil unless error.is_a?(GithubClient::GithubConnectionFailure)

      FailureProblems.declare(:github_api_transient, { error_class: error.class.name, connection_error: error.message.to_s.truncate(200) })
    end

    def response_status(error)
      error.respond_to?(:response_status) ? error.response_status : nil
    end

    # Primary and secondary rate limits arrive as 403 bodies Octokit turns
    # into TooManyRequests / AbuseDetected; a plain 429 has no dedicated class.
    def rate_limited?(error, status)
      error.is_a?(Octokit::TooManyRequests) || error.is_a?(Octokit::AbuseDetected) || status.to_i == 429
    end

    def server_error?(error, status)
      error.is_a?(Octokit::ServerError) || status.to_i.between?(500, 599)
    end

    # 404, 422, 409 and the like: GitHub understood the request and said no.
    # The same request gets the same answer.
    def client_error?(error, status)
      error.is_a?(Octokit::ClientError) || status.to_i.between?(400, 499)
    end
  end
end
