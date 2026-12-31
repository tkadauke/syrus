module SlugRefs
  module Types
    class Job
      include Syrus::Plugin::SlugType

      def self.prefix = "JOB"
      def self.display_label = "Job"
      def self.preview_available? = true
      def self.client_path(id) = "/jobs/#{canonical_slug(id)}"

      def self.navigation_category = "jobs"
      def self.navigation_title(record) = record.title

      def self.record_for(id, user:)
        records_for([ id ], user:)[id]
      end

      def self.records_for(ids, user:)
        return {} unless user

        scope = user.admin? ? ::Job.all : ::Job.visible_to(user)
        scope.where(id: ids).index_by(&:id)
      end

      def self.web_path(record)
        "/jobs/#{canonical_slug(record.id)}"
      end

      def self.api_preview_path(record)
        "/api/v1/app/jobs/#{canonical_slug(record.id)}"
      end
    end
  end
end
