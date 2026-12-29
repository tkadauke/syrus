module Incidents
  class SlugType
    def self.record_for(id, user:) = Policy.new(user).scope.find_by(id: id)
    def self.web_path(record) = record.web_path
    def self.api_preview_path(record) = "/api/v1/app/incidents/#{record.display_id}/preview"
  end
end
