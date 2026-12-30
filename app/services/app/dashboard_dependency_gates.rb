module App
  # Evaluate before pagination for filters and counts, and on preloaded records
  # for row details. Never call Epic#releases_jobs_for_execution? from a read:
  # early execution can persist a stack anchor.
  class DashboardDependencyGates
    STACK_WAIT_REASONS = [ StepDispatcher::STACK_BLOCK_REASON, StepDispatcher::FAN_IN_BLOCK_REASON ].freeze

    def self.blocked_ids(scope)
      ids = []
      Job.where(id: scope.open_threads.reselect(:id).reorder(nil))
        .select(:id, :user_id, :repository_id, :epic_id, :state, :stack_base, :dependencies_overridden_at)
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
      @fan_in = fan_in_stalls(jobs)
    end

    def epic_prerequisite_job_ids(epic_ids)
      @unfinished.values_at(*epic_ids).flatten.filter_map(&:depends_on_job_id)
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
      unmet = job.dependencies.reject do |edge|
        (strict || edge.pending?) ? succeeded?(edge) : edge.execution_dependency_satisfied?
      end.sort_by(&:id)
      return [ :fan_in ] if unmet.empty? && @fan_in.include?(job.id)

      unmet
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

    # The resolver also records a generic stack wait when each implementation
    # is usable but no single branch contains the others. Recheck the graph
    # before showing that wait, even if the dispatcher has yet to retry.
    def fan_in_stalls(jobs)
      candidates = jobs.select do |job|
        !job.closed? && !landing?(job) && !job.dependencies_overridden_at && job.dependencies.size > 1
      end
      return Set.new if candidates.empty?

      recorded = WorkUnits::Ownership.blocked_unit_job_ids_scope(reasons: STACK_WAIT_REASONS)
        .where(job_id: candidates.map(&:id)).pluck(:job_id, "work_units.blocked_reason", "work_units.blocked_details")
        .filter_map do |id, reason, details|
          id if reason == StepDispatcher::FAN_IN_BLOCK_REASON || details.to_h["kind"] == "fan_in_base_unavailable"
        end.to_set
      candidates.select! { |job| recorded.include?(job.id) }
      targets = candidates.flat_map { |job| job.dependencies.filter_map(&:depends_on_job) }
      preload_heads(targets.select { |parent| parent.open? && !parent.implemented? })

      parents = {}
      candidates.each do |job|
        ids = stack_parent_ids(job)
        parents[job.id] = ids if ids.size > 1
      end
      return Set.new if parents.empty?

      independent_stacks(parents)
    end

    # The resolver stacks on unresolved edges first. When all edges have
    # succeeded, open branches (including approved siblings) still need a base.
    def stack_parent_ids(job)
      edges = job.dependencies
      internal = job.epic_id && edges.any? { |edge| edge.depends_on_job&.epic_id == job.epic_id }
      return [] if job.stack_base_main? && !internal

      unresolved = edges.reject { |edge| succeeded?(edge) }
      (unresolved.presence || edges).filter_map do |edge|
        parent = edge.depends_on_job
        next unless parent&.open? && parent.repository_id == job.repository_id
        next unless parent.pr_number.present? && parent.branch_name.present? && parent.head_sha.present?

        parent.id
      end.uniq
    end

    # Match JobStackResolver#stack_parent_for in one batched traversal. A
    # single remaining tip contains every other prerequisite transitively.
    def independent_stacks(parents)
      roots = JobDependency.resolved.where(job_id: parents.values.flatten.uniq).select(:job_id, :depends_on_job_id)
      pairs = JobDependency.connection.select_rows(<<~SQL)
        WITH RECURSIVE reachable(root_id, parent_id) AS (
          #{roots.to_sql}
          UNION
          SELECT reachable.root_id, edges.depends_on_job_id
          FROM reachable JOIN job_dependencies edges ON edges.job_id = reachable.parent_id
          WHERE edges.depends_on_job_id IS NOT NULL
        )
        SELECT root_id, parent_id FROM reachable
      SQL
      ancestors = pairs.group_by(&:first).transform_values { |rows| rows.map(&:last) }
      parents.reject do |_, ids|
        inherited = ids.flat_map { |id| ancestors.fetch(id, []) }
        (ids - inherited).one?
      end.keys.to_set
    end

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
