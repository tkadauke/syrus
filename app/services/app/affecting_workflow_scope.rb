module App
  class AffectingWorkflowScope
    include Rails.application.routes.url_helpers

    def self.for(type)
      {
        "job" => JobScope,
        "epic" => EpicScope,
        "repository" => RepositoryScope
      }.fetch(type.to_s, OtherScope)
    end

    def initialize(unit:, current_job:, visible_scopes: {})
      @unit = unit
      @current_job = current_job
      @visible_scopes = visible_scopes
    end

    class JobScope < AffectingWorkflowScope
      def as_json
        { type: "job", id: @unit.scope_id, label: @unit.scope_id == @current_job.id ? @current_job.slug : "JOB-#{@unit.scope_id}" }
      end
    end

    class EpicScope < AffectingWorkflowScope
      def as_json
        epic = @visible_scopes.fetch([ "epic", @unit.scope_id ], nil)
        { type: "epic", id: epic&.id, label: epic&.display_number, path: epic ? epic_path(epic) : nil }
      end
    end

    class RepositoryScope < AffectingWorkflowScope
      def as_json
        return { type: "job_bundle", id: nil, label: "Job bundle" } if @unit.kind.to_s.include?("bundle")

        { type: "repository", id: nil, label: "Repository" }
      end
    end

    class OtherScope < AffectingWorkflowScope
      def as_json
        { type: "other", id: nil, label: @unit.scope_type.to_s.humanize }
      end
    end
  end
end
