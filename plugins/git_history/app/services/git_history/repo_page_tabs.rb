module GitHistory
  class RepoPageTabs
    def self.repo_page_tabs(repository:, user:, navigation: false)
      return [] unless navigation || Syrus::Host::RepositoryRecord.accessible_to(user).exists?(id: repository.id)

      [
        {
          id: "git_history.git_history",
          label: "Git History",
          label_key: "git_history:nav_git_history",
          path: "/repositories/#{repository.id}/plugin/git_history",
          # React derives its client-side route from `paths`, not `path` --
          # so a tab that declares only `path` reaches the SPA shell on hard
          # reload (the host's blanket route covers that) but renders nothing,
          # because React has no route for it. That is the exact bug this
          # extension point was built to prevent, and this tab still had it.
          paths: [ "/repositories/#{repository.id}/plugin/git_history" ],
          component: "git_history/GitHistory",
          order: 40
        }
      ]
    end
  end
end
