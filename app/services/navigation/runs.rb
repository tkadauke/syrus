module Navigation
  module Runs
    extend self

    def navigation
      { key: "runs", owns: %w[entity:run], routes: [ "/jobs/:id/runs/:id" ],
        minQueryLength: 4, pattern: "^[Rr][Uu][Nn]", categories: %w[jobs] }
    end

    def search(query, context)
      number = query[/\Arun[- ]?([1-9]\d{0,18})\z/i, 1]
      return [] unless number && !context.cancelled?

      visible(context).where(id: number).pluck(:id).map { |id| { id: identity(id), matchKind: "exact" } }
    end

    def resolve(ids, context)
      numbers = ids.filter_map { |key| key[/\Aentity:run:([1-9]\d{0,18})\z/, 1] }
      return [] if numbers.empty? || context.cancelled?

      visible(context).where(id: numbers).limit(context.limit)
        .pluck(:id, :job_id, "workflows.id", "jobs.repository_id", "jobs.issue_title", "repositories.owner", "repositories.name")
        .map do |id, job_id, workflow_id, repository_id, title, owner, name|
          job = App::Presentation.job_slug(job_id)
          { id: identity(id), category: "jobs", title: I18n.t("api.navigation.run", id:), slug: "RUN-#{id}",
            repositoryId: repository_id, repository: "#{owner}/#{name}", subtitle: title,
            breadcrumbs: [ job, "WF-#{workflow_id}" ], parentId: Syrus::Host::Navigation.slug("WF", workflow_id),
            url: "/jobs/#{job_id}/runs/#{id}" }
        end
    end

    private

    def identity(id) = Syrus::Host::Navigation.entity("run", id)

    def visible(context)
      Run.with_job_workflow.joins(job: :repository)
        .merge(Job.visible_to(context.user).where(repository_id: context.repository_ids))
    end
  end
end
