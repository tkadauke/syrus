module AgentActivity
  # One row per Agent with at least one spawned agent process. Workflow-backed
  # Agents keep canonical Job visibility plus effective-ownership scoping; chat-backed
  # Agents are always self-scoped to the requesting user, including on the
  # admin page; design-doc-backed Agents use DesignDoc.visible_to.
  class SessionsQuery
    DEFAULT_PER = 20
    MAX_PER = 100

    def self.call(...) = new(...).call

    def self.base_relation
      Syrus::Host::AgentRecord
        .where(agent_process_exists_sql)
    end

    def self.visible_relation(scope:, user:)
      relation = base_relation
      return relation.where(admin_visibility_sql(user)) if scope == :admin

      visible_job_ids = Syrus::Host::JobRecord.visible_to(
        user,
        scope: Syrus::Host::JobRecord.accessible_to(user).or(Syrus::Host::JobRecord.effectively_owned_by(user))
      ).select(:id)
      relation.where(operator_visibility_sql(user, visible_job_ids))
    end

    def self.find_visible(id:, scope:, user:)
      return unless id.to_s.match?(/\A[1-9]\d{0,18}\z/)

      visible_relation(scope:, user:).find_by(id:)
    end

    def self.latest_process_started_sql
      "(
        SELECT MAX(spawned_processes.started_at)
        FROM spawned_processes
        WHERE spawned_processes.agent_id = agents.id
          AND spawned_processes.kind = 'agent'
      )"
    end

    def self.agent_process_exists_sql
      "EXISTS (
        SELECT 1
        FROM spawned_processes
        WHERE spawned_processes.agent_id = agents.id
          AND spawned_processes.kind = 'agent'
      )"
    end

    def self.running_process_exists_sql
      "EXISTS (
        SELECT 1
        FROM spawned_processes
        WHERE spawned_processes.agent_id = agents.id
          AND spawned_processes.kind = 'agent'
          AND spawned_processes.finished_at IS NULL
      )"
    end

    # Agents whose latest agent process ended with +outcome+. It starts from
    # the processes with that outcome and reads them from an index alone.
    # Reading each visible agent's latest process row instead took over ten
    # seconds on a cold cache, since those rows lie scattered across the
    # whole process table.
    def self.latest_process_outcome_sql(outcome)
      sanitize_sql([
        "agents.id IN (
          SELECT latest_sp.agent_id
          FROM spawned_processes latest_sp
          WHERE latest_sp.kind = 'agent'
            AND latest_sp.outcome = ?
            AND NOT EXISTS (
              SELECT 1
              FROM spawned_processes newer_sp
              WHERE newer_sp.kind = 'agent'
                AND newer_sp.agent_id = latest_sp.agent_id
                AND (
                  newer_sp.started_at > latest_sp.started_at
                  OR (newer_sp.started_at = latest_sp.started_at AND newer_sp.id > latest_sp.id)
                )
            )
        )",
        outcome
      ])
    end

    def self.workflow_agent_sql(visible_job_ids)
      sanitize_sql([
        "(
          agents.resumable_type = 'Run'
          AND EXISTS (
            SELECT 1
            FROM runs
            INNER JOIN steps ON steps.id = runs.step_id
            WHERE runs.id = agents.resumable_id
              AND runs.job_id IN (?)
              AND steps.kind IN (?)
          )
        )",
        visible_job_ids,
        Syrus::Host::Step::AGENTIC_KINDS
      ])
    end

    def self.chat_agent_sql(user)
      sanitize_sql([
        "(
          agents.resumable_type = 'ChatSession'
          AND EXISTS (
            SELECT 1
            FROM chat_sessions
            WHERE chat_sessions.id = agents.resumable_id
              AND chat_sessions.user_id = ?
          )
        )",
        user.id
      ])
    end

    def self.design_doc_agent_sql(user)
      sanitize_sql([
        "(
          agents.resumable_type = 'DesignDocs::DesignDocAgentRun'
          AND EXISTS (
            SELECT 1
            FROM design_doc_agent_runs
            INNER JOIN design_docs
              ON design_docs.id = design_doc_agent_runs.design_doc_id
            WHERE design_doc_agent_runs.id = agents.resumable_id
              AND (
                design_docs.owner_user_id = ?
                OR EXISTS (
                  SELECT 1
                  FROM design_doc_collaborators
                  WHERE design_doc_collaborators.design_doc_id = design_docs.id
                    AND design_doc_collaborators.user_id = ?
                )
                OR (
                  design_docs.visibility = 'public'
                  AND EXISTS (
                    SELECT 1
                    FROM design_doc_repositories
                    WHERE design_doc_repositories.design_doc_id = design_docs.id
                      AND design_doc_repositories.repository_id IN (?)
                  )
                )
              )
          )
        )",
        user.id,
        user.id,
        Syrus::Host::RepositoryRecord.accessible_to(user).select(:id)
      ])
    end

    def self.operator_visibility_sql(user, visible_job_ids)
      [ workflow_agent_sql(visible_job_ids), chat_agent_sql(user), design_doc_agent_sql(user) ].join(" OR ")
    end

    def self.admin_visibility_sql(user)
      [ workflow_admin_agent_sql, chat_agent_sql(user), design_doc_admin_agent_sql ].join(" OR ")
    end

    def self.workflow_admin_agent_sql
      sanitize_sql([
        "(
          agents.resumable_type = 'Run'
          AND EXISTS (
            SELECT 1
            FROM runs
            INNER JOIN steps ON steps.id = runs.step_id
            WHERE runs.id = agents.resumable_id
              AND steps.kind IN (?)
          )
        )",
        Syrus::Host::Step::AGENTIC_KINDS
      ])
    end

    def self.design_doc_admin_agent_sql
      "agents.resumable_type = 'DesignDocs::DesignDocAgentRun'"
    end

    def initialize(scope:, user:, filter:, page: 1, per: DEFAULT_PER)
      @visibility_scope = scope
      @user = user
      @filter = filter
      @page = [ page.to_i, 1 ].max
      @per = (per.presence || DEFAULT_PER).to_i.clamp(1, MAX_PER)
    end

    def call
      visible = self.class.visible_relation(scope: @visibility_scope, user: @user)
      filtered = @filter.apply(visible)
      offset = (@page - 1) * @per

      rows = filtered
        .includes(:resumable)
        .order(Arel.sql("#{self.class.latest_process_started_sql} DESC"), id: :desc)
        .offset(offset)
        .limit(@per + 1)
        .to_a
      has_more = rows.length > @per
      rows = rows.first(@per)
      total = total_for(filtered, offset: offset, rows_count: rows.length, has_more: has_more)
      preload_agent_processes(rows)
      preload_resumable_context(rows)

      {
        rows: rows,
        total: total,
        page: @page,
        per: @per,
        running_count: self.class.capped_count(visible.where(self.class.running_process_exists_sql))
      }
    end

    def self.count_for_smart_folder(base_scope, folder)
      filter = folder.filter.presence || Syrus::Host::Filters::Ast.serialize(Syrus::Host::Filters::Ast::EMPTY)
      ast = Syrus::Host::Filters::Ast.parse(filter)

      if ast == Syrus::Host::Filters::Ast::EMPTY
        count = capped_count(base_scope)
        return { count: count, count_capped: count >= Syrus::Host::SmartFolder::COUNT_CAP }
      end
      return exact_status_count(base_scope, ast.children.first.value) if single_status_filter?(ast)

      nil
    end

    def self.capped_count(scope, limit: Syrus::Host::SmartFolder::COUNT_CAP)
      Syrus::Host::Filters::BaseFilter.capped_count(scope, limit: limit)
    end

    def self.single_status_filter?(ast)
      ast.is_a?(Syrus::Host::Filters::Ast::AndNode) &&
        ast.children.one? &&
        ast.children.first.is_a?(Syrus::Host::Filters::Ast::Chip) &&
        ast.children.first.field == "status" &&
        ast.children.first.op == "is"
    end
    private_class_method :single_status_filter?

    def self.exact_status_count(scope, status)
      predicate = status.to_s == "running" ? running_process_exists_sql : latest_process_outcome_sql(status.to_s)

      scope.where(predicate).except(:select, :order).count
    end
    private_class_method :exact_status_count

    def self.sanitize_sql(array)
      ActiveRecord::Base.sanitize_sql_array(array)
    end
    private_class_method :sanitize_sql

    private

    def total_for(filtered, offset:, rows_count:, has_more:)
      return filtered.except(:select, :order).count unless @filter.empty?

      offset + rows_count + (has_more ? 1 : 0)
    end

    def preload_resumable_context(agents)
      resumables_by_type = agents.group_by(&:resumable_type).transform_values { |rows| rows.map(&:resumable).compact }
      preload(resumables_by_type["Run"], [ { job: :repository }, { step: :workflow } ])
      preload(resumables_by_type["ChatSession"], [ { repository_attachments: :attachable } ])
      preload(resumables_by_type["DesignDocs::DesignDocAgentRun"], [ { design_doc: :repositories }, :thread ])
    end

    def preload_agent_processes(agents)
      scope = Syrus::Host::SpawnedProcess
        .where(kind: "agent")
        .select(:id, :agent_id, :kind, :started_at, :finished_at, :outcome)
      ActiveRecord::Associations::Preloader.new(
        records: agents,
        associations: :spawned_processes,
        scope: scope
      ).call
    end

    def preload(records, associations)
      return if records.blank?

      ActiveRecord::Associations::Preloader.new(records: records, associations: associations).call
    end
  end
end
