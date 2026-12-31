module Incidents
  class RepoPageTabs
    include Syrus::Host::RepoPageTab

    def self.repo_page_tabs(repository:, user:, navigation: false)
      return [] unless navigation || Policy.new(user).repositories.exists?(id: repository.id)

      path = "/repositories/#{repository.id}/plugin/incidents"
      [ {
        id: "incidents.repository", label: I18n.t("incidents.title"), path: path,
        paths: [ path ], component: "incidents/RepositoryIncidents", order: 36
      } ]
    end
  end
end
