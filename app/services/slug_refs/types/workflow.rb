module SlugRefs
  module Types
    class Workflow
      include Syrus::Plugin::SlugType

      def self.prefix = "WF"
      def self.type_key = "workflow"
      def self.display_label = "Workflow"
      def self.preview_available? = true
      def self.navigation_category = "all"
      def self.navigation_title(record) = record.job.title

      def self.record_for(id, user:)
        records_for([ id ], user:)[id]
      end

      def self.records_for(ids, user:)
        return {} unless user

        scope = user.admin? ? ::Workflow.all : ::Workflow.where(job_id: ::Job.visible_to(user).select(:id))
        scope.where(id: ids).includes(:job).index_by(&:id)
      end

      def self.web_path(record)
        "/jobs/#{record.job_id}?tab=workflows#workflow-#{record.id}"
      end

      def self.api_preview_path(record)
        "/api/v1/app/workflows/#{record.id}/preview"
      end
    end
  end
end
