class RefreshRepoDefaultBranchSyrusYmlJob < ApplicationJob
  queue_as :polling

  def perform(repository_id, user_id)
    repository = Repository.find(repository_id)
    user = User.find(user_id)
    RepoDefaultBranchSyrusYml.new(repository: repository, user: user).resolve
  end
end
