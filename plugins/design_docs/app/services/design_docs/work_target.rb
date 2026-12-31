module DesignDocs
  class WorkTarget
    def self.target_type = "doc"

    def self.resolve_many(type:, ids:, repositories:, user:, delegated:)
      return unless type == target_type && DesignDocs.enabled?

      scope = DesignDoc.visible_to(user)
      scope = scope.where(id: DesignDocRepository.where(repository_id: repositories.select(:id)).select(:design_doc_id)) if delegated
      scope.where(id: ids).to_h do |doc|
        [ doc.id.to_s, { title: doc.title, path: "/design_docs/#{doc.id}" } ]
      end
    end
  end
end
