# Polling fallback for `deploy.trigger: [push]`: fans out one
# PollDeployPushJob per active repository. Repositories that don't opt in cost
# one cached `.syrus.yml` read.
class PollAllDeployPushesJob < ApplicationJob
  include SkipIfPending

  queue_as :polling

  def perform
    return if AppSetting.polling_paused?

    repository_ids = Repository.active.find_each.filter_map do |repository|
      repository.id unless repository.github_api_rate_limited_for?
    end
    PollDeployPushJob.perform_later_missing_simple_args(repository_ids.map { |id| [ id ] })
  end
end
