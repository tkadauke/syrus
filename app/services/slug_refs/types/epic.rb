module SlugRefs
  module Types
    class Epic
      include Syrus::Plugin::SlugType

      def self.prefix = "EPIC"
      def self.display_label = "Epic"
      def self.preview_available? = true
      def self.client_path(number) = "/epics/#{canonical_slug(number)}"

      def self.navigation_category = "epics"
      def self.navigation_title(record) = record.title

      def self.record_for(id, user:)
        records_for([ id ], user:)[id]
      end

      def self.records_for(ids, user:)
        return {} unless user

        scope = user.admin? ? ::Epic.all : ::Epic.accessible_to(user)
        scope.where(number: ids).index_by(&:number)
      end

      def self.web_path(record)
        "/epics/#{canonical_slug(record.number)}"
      end

      def self.api_preview_path(record)
        "/api/v1/app/epics/#{canonical_slug(record.number)}"
      end
    end
  end
end
