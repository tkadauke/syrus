module DesignDocs
  class WorkTarget
    def self.target_type = "doc"

    def self.resolve(type:, id:, repositories:, user:, delegated:)
      return unless type == target_type && DesignDocs.enabled?

      scope = DesignDoc.visible_to(user)
      scope = scope.where(id: DesignDocRepository.where(repository_id: repositories.select(:id)).select(:design_doc_id)) if delegated
      doc = scope.find_by(id: id)
      { title: doc.title, path: "/design_docs/#{doc.id}" } if doc
    end
  end
end
