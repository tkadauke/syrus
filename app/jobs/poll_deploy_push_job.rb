# Compares a push-opted-in repository's default-branch head with the last head
# this poll saw and, when it moved, runs the same push trigger a webhook would.
# Pushes made by Syrus's own landings are harmless here: MaybeDeployJob never
# launches a second deploy while one is active or for an already-deployed sha.
class PollDeployPushJob < ApplicationJob
  include SkipIfPending

  queue_as :polling

  limits_concurrency to: 1, key: ->(repository_id, *) { "deploy_push_poll:#{repository_id}" }

  def perform(repository_id)
    repository = Repository.find_by(id: repository_id)
    return unless repository && !repository.archived?
    return if repository.github_api_rate_limited_for?

    deploy_config = App::DeployAvailability.deploy_config(repository)
    return unless deploy_config&.trigger?("push")

    head = GithubClient.for(repository: repository, user: repository.user)
      .branch_head_sha(repository.slug, repository.default_branch).to_s.presence
    return if head.blank?

    cache_key = "deploy_push_poll:#{repository.id}:head"
    return if Rails.cache.read(cache_key) == head

    DeployContinuousTrigger.after_push!(repository)
    Rails.cache.write(cache_key, head)
  end
end
