module App
  # Evaluate before pagination for filters and counts, and on preloaded records
  # for row details. Never call Epic#releases_jobs_for_execution? from a read:
  # early execution can persist a stack anchor.
  class DashboardDependencyGates
    def self.blocked_ids(scope)
      ids = []
      Job.where(id: scope.open_threads.reselect(:id).reorder(nil))
        .select(:id, :user_id, :epic_id, :state, :dependencies_overridden_at)
        .find_in_batches do |jobs|
          gates = new(jobs)
          jobs.each { |job| ids << job.id if gates.unmet(job).any? }
        end
      ids
    end

    def initialize(jobs, details: false)
      preload(jobs, [ :dependencies, :epic ])
      dependencies = jobs.flat_map { |job| job.dependencies.to_a }
      preload(dependencies, [ :depends_on_epic, :depends_on_job ])
      stages = dependencies.select { |edge| edge.satisfaction_mode == "deployment_stage" }
      preload(stages, depends_on_job: :deployment_stage_statuses)
      if details
        preload(stages, depends_on_job: :repository)
        preload(dependencies, :unresolved_chat_proposal)
      end
      preload_heads(dependencies.filter_map(&:depends_on_job).select(&:implemented?))
      @references = referenced_epics(dependencies.select(&:pending?))
      epics = jobs.filter_map(&:epic).uniq
      preload(epics, dependencies: [ :depends_on_epic, :depends_on_job ])
      @unfinished = epics.to_h { |epic| [ epic.id, epic.dependencies.reject(&:dependency_succeeded?).sort_by(&:id) ] }
      @early = early_releases(epics)
    end

    def unmet(job)
      return [] if job.closed?

      epic = job.epic
      if epic
        unfinished = @unfinished.fetch(epic.id)
        if unfinished.any? && (landing?(job) || !@early.include?(epic.id))
          return [ unfinished.first ]
        end
        return [ epic ] unless epic.in_progress? || epic.done?
      end
      return [] if job.dependencies_overridden_at

      strict = landing?(job)
      job.dependencies.reject do |edge|
        (strict || edge.pending?) ? succeeded?(edge) : edge.execution_dependency_satisfied?
      end.sort_by(&:id)
    end

    def landing?(job)
      job.implemented? || job.approved? || job.landing?
    end

    def succeeded?(edge)
      return edge.dependency_succeeded? unless edge.pending?

      epic = @references[reference_key(edge)]
      epic.present? && (epic.done? || (edge.satisfaction_mode == "closed" && epic.archived?))
    end

    private

    def preload(records, associations)
      ActiveRecord::Associations::Preloader.new(records: records, associations: associations).call if records.any?
    end

    def preload_heads(jobs)
      return if jobs.empty?

      ActiveRecord::Associations::Preloader.new(
        records: jobs, associations: :runs,
        scope: Run.select(:id, :job_id, :created_at, :head_sha).where.not(head_sha: [ nil, "" ])
      ).call
    end

    def early_releases(epics)
      candidates = epics.select { |epic| (epic.in_progress? || epic.done?) && @unfinished[epic.id].any? }
      return [] if candidates.empty? || !Feature.early_epic_dependency_execution_enabled?

      upstreams = candidates.flat_map { |epic| @unfinished[epic.id].filter_map(&:depends_on_epic) }.uniq
      all = candidates + upstreams
      preload(all, [ :repository, :jobs ])
      preload_heads(upstreams.flat_map { |epic| epic.jobs.to_a })
      ids = all.flat_map { |epic| epic.jobs.map(&:id) }
      edges = JobDependency.where(job_id: ids, depends_on_job_id: ids).pluck(:job_id, :depends_on_job_id).group_by(&:first)
      candidates.filter_map do |epic|
        policy = EpicDependencyExecutionPolicy::Linear.new(epic)
        epic.id if policy.anchor_candidates(@unfinished[epic.id], edges_by_job_id: edges)
      end
    end

    # JobDependency#referenced_epic resolves pending GitHub references in the
    # creating user's repositories. Fetch the same targets in one query.
    def reference_key(edge)
      [ edge.job.user_id, edge.unresolved_owner, edge.unresolved_repo, "https://github.com/#{edge.unresolved_owner}/#{edge.unresolved_repo}/issues/#{edge.unresolved_number}" ]
    end

    def referenced_epics(pending)
      return {} if pending.empty?

      keys = pending.map { |edge| reference_key(edge) }
      Epic.joins(:repository).where(github_issue_url: keys.map(&:last), repositories: { user_id: keys.map(&:first) })
        .preload(:repository).index_by do |epic|
          repo = epic.repository
          [ repo.user_id, repo.owner, repo.name, epic.github_issue_url ]
        end
    end
  end
end
