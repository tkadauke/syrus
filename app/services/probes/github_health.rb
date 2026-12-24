module Probes
  # GitHub's API is usable for the repository's owner: no rate-limit or auth
  # block is recorded against them.
  class GithubHealth < Base
    probe_name :github_health

    def call(repository:, **)
      owner = repository.user
      return unavailable(:no_api_user, evidence: { repository: repository.slug }) unless owner
      return passed(evidence: { repository: repository.slug }) unless owner.gh_api_blocked?

      failed(:github_api_blocked, evidence: { repository: repository.slug, reason: owner.gh_api_blocked_reason }.compact)
    end
  end
end
