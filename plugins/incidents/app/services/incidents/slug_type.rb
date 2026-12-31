module Incidents
  class SlugType
    def self.record_for(id, user:) = records_for([ id ], user:)[id]

    def self.records_for(ids, user:)
      return {} unless user

      Policy.new(user).scope.where(id: ids).index_by(&:id)
    end

    def self.web_path(record) = record.web_path
    def self.api_preview_path(record) = "/api/v1/app/incidents/#{record.display_id}/preview"
  end
end
