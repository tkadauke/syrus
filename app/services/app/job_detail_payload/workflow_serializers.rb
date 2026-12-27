module App
  class JobDetailPayload
    module WorkflowSerializers
      extend ActiveSupport::Concern

      # Execution-graph serialization extracted from JobDetailPayload: the paginated
      # workflow list, and the per-step / per-run / process / failure-classification /
      # diagnostic / health-snapshot / agent-session JSON. Mixed back in via
      # ActiveSupport::Concern, so it reads the same @job/@user/@params, the
      # WORKFLOWS_PER_PAGE constant on the class body, and the shared iso8601 /
      # owner_json helpers through the include ancestry.

      AgentSessionSummary = Data.define(:session_id, :provider, :transcript_pruned, :transcript_bytes, :transcript_lines)
      MAX_RUNS_PER_STEP = [ Integer(ENV["SYRUS_JOB_DETAIL_MAX_RUNS_PER_STEP"], exception: false) || 20, 1 ].max
      MAX_COMMAND_SPANS_PER_RUN = [ Integer(ENV["SYRUS_JOB_DETAIL_MAX_COMMAND_SPANS_PER_RUN"], exception: false) || 50, 1 ].max
      MAX_AFFECTING_MEMBERS = 5
      ACTIVE_RUN_STATES = %w[queued running].freeze
      GRADER_DETAIL_EXCLUDED_KEYS = %w[
        log_bytes
        log_path
        output
        output_tail
      ].freeze
      # Common grader-name segments whose title-cased form reads wrong
      # ("Rspec", "Ci") -- everything else falls back to plain capitalization.
      GRADER_NAME_WORD_OVERRIDES = { "rspec" => "RSpec", "ci" => "CI", "api" => "API", "db" => "DB" }.freeze

      def workflows_etag
        [ App::JobWorkflowsSnapshotCache.fingerprint(
          job: @job, page: workflows_page, admin: @user.admin?, evidence_access: review_evidence_access?
        ), affecting_workflows_fingerprint ].join(":")
      end

      # Stable operator-facing projection of active WorkUnits that include this
      # Job. This intentionally stays much smaller than the debug WorkUnit
      # payload and follows membership rather than Workflow#job_id.
      def active_affecting_workflows_json
        visible_job_ids = visible_affecting_job_ids
        entries = work_unit_members_for_job.filter_map do |member|
          unit = member.work_unit
          workflow = unit.workflow
          [ unit, workflow ] if workflow && visible_job_ids.include?(workflow.job_id)
        end.uniq { |_unit, workflow| workflow.id }
        navigation_pages = affecting_workflow_navigation_pages(entries.map(&:last))
        visible_scopes = visible_affecting_scopes(entries.map(&:first))

        entries.map do |unit, workflow|
          other_members = affecting_members_by_unit_id.fetch(unit.id, [])
            .map { |candidate| { id: candidate.job_id, slug: candidate.job.slug, path: job_path(candidate.job_id) } }
          visible_other_count = affecting_member_counts_by_unit_id.fetch(unit.id, 0)
          current_step = current_work_unit_step_json(unit)

          {
            workflow_id: workflow.id,
            workflow_slug: workflow.slug,
            workflow_path: workflow_navigation_path(workflow, page: navigation_pages.fetch(workflow.id)),
            workflow_kind: workflow.trigger_kind,
            workflow_label: Workflow::TriggerKind.label_for(workflow.trigger_kind),
            workflow_state: workflow.state,
            work_unit_id: unit.id,
            work_unit_kind: unit.kind,
            work_unit_state: unit.state,
            directly_owned: workflow.job_id == @job.id,
            responsible_for_summary_state: summary_state(@job) != @job.state,
            summary_state: summary_state(@job),
            owning_job: { id: workflow.job_id, slug: workflow.job.slug, path: job_path(workflow.job_id) },
            scope: App::AffectingWorkflowScope.for(unit.scope_type)
              .new(unit: unit, current_job: @job, visible_scopes: visible_scopes).as_json,
            current_step: current_step,
            progress_label: current_step ? "#{current_step[:display_name]} · #{current_step[:state].to_s.humanize}" : workflow.state.humanize,
            blocked_reason: unit.blocked_reason,
            blocked_label: unit.blocked_reason.present? ? blocked_reason_label(unit.blocked_reason) : nil,
            started_at: iso8601(unit.started_at || workflow.started_at),
            other_members: other_members,
            other_members_count: visible_other_count,
            other_members_truncated: visible_other_count > other_members.length
          }
        end
      end

      def workflows_json
        workflows = App::JobWorkflowsSnapshotCache.fetch(
          job: @job, page: workflows_page, admin: @user.admin?, evidence_access: review_evidence_access?, variant: @workflow_detail ? :detail : :summary
        ) do
          PerformanceLogging.phase("job_detail.workflows.serialize", job_id: @job.id, page: workflows_page) do
            paginated_workflows.map do |workflow|
              workflow_json(workflow, navigation_page: workflows_page)
            end
          end
        end

        workflows
      end

      def review_evidence_access? = @user.admin? || @job.user_id == @user.id

      def workflow_preview_payload(workflow)
        @serialized_workflows = [ workflow ]
        ordered = workflow.steps.reorder(:position, :id).to_a
        selected = App::WorkflowPreviewStepSelector.new(
          ordered.map { |step| { id: step.id, state: step.state, display_status: step.state } },
          active: !workflow.terminal?
        ).call
        step_ids = selected.filter_map { |row| row[:id] || row["id"] }
        @visible_step_ids_by_workflow_id = { workflow.id => step_ids }
        @workflow_detail = true
        serialized = workflow_json(workflow)
        serialized_steps = serialized.fetch(:steps).index_by { |step| step.fetch(:id) }
        {
          id: workflow.id,
          slug: workflow.slug,
          path: serialized.fetch(:path),
          trigger_kind: workflow.trigger_kind,
          trigger_label: Workflow::TriggerKind.label_for(workflow.trigger_kind),
          state: workflow.state,
          steps: selected.map do |row|
            next row if row[:ellipsis]

            step = serialized_steps.fetch(row.fetch(:id))
            { id: step.fetch(:id), display_name: step.fetch(:display_name), status: step.fetch(:display_status) }
          end
        }
      end

      def workflow_detail_payload(workflow)
        @serialized_workflows = [ workflow ]
        @workflow_detail = true
        { workflow: workflow_json(workflow) }
      end

      def work_units_json
        return [] if @job.closed?

        work_unit_members_for_job.map do |member|
          work_unit_json(member.work_unit, member)
        end
      end

      def active_work_json
        return nil if @job.closed?

        member = active_work_unit_member_for_job
        return nil unless member

        work_unit_json(member.work_unit, member).merge(
          current_step: current_work_unit_step_json(member.work_unit)
        )
      end

      def current_intent_json
        intent = current_work_intent_for_job
        return nil unless intent

        {
          id: intent.id,
          kind: intent.kind,
          label: intent_label(intent),
          state: intent.state,
          scope_type: intent.scope_type,
          scope_id: intent.scope_id,
          wait_reason: intent.wait_reason,
          wait_label: intent.wait_reason.present? ? blocked_reason_label(intent.wait_reason) : nil,
          wait_until: iso8601(intent.wait_until),
          wait_details: intent.wait_details.presence,
          execution_status: intent_execution_status(intent),
          execution_label: intent_execution_label(intent),
          requested_at: iso8601(intent.requested_at),
          satisfied_at: iso8601(intent.satisfied_at),
          cancelled_at: iso8601(intent.cancelled_at)
        }
      end

      def work_unit_json(unit, member)
        workflow = unit.workflow
        {
          id: unit.id,
          kind: unit.kind,
          label: work_unit_label(unit),
          state: unit.state,
          work_intent_id: unit.work_intent_id,
          workflow_id: unit.workflow_id,
          workflow_slug: workflow&.slug,
          workflow_trigger_kind: workflow&.trigger_kind,
          workflow_state: workflow&.state,
          workflow_attached_job_id: workflow&.job_id,
          workflow_attached_job_slug: workflow_attached_job_slug(workflow),
          member_role: member.role,
          scope_type: unit.scope_type,
          scope_id: unit.scope_id,
          blocked_reason: unit.blocked_reason,
          blocked_label: unit.blocked_reason.present? ? blocked_reason_label(unit.blocked_reason) : nil,
          blocked_until: iso8601(unit.blocked_until),
          blocked_details: unit.blocked_details.presence,
          parent_work_unit_id: unit.parent_work_unit_id,
          parent_work_unit_kind: unit.parent_work_unit&.kind,
          parent_work_unit_label: unit.parent_work_unit ? work_unit_label(unit.parent_work_unit) : nil,
          preemption_reason: unit.preemption_reason,
          preempted_by_work_unit_id: unit.preempted_by_work_unit_id,
          preempted_by_work_unit_kind: unit.preempted_by_work_unit&.kind,
          preempted_by_work_unit_label: unit.preempted_by_work_unit ? work_unit_label(unit.preempted_by_work_unit) : nil,
          workflow: nil,
          created_at: iso8601(unit.created_at),
          started_at: iso8601(unit.started_at),
          finished_at: iso8601(unit.finished_at)
        }
      end

      def active_work_unit_member_for_job
        return nil if @job.closed?

        @active_work_unit_member_for_job ||= work_unit_members_for_job.first
      end

      def current_work_intent_for_job
        return nil if @job.closed?

        @current_work_intent_for_job ||= begin
          active_work_unit_member_for_job&.work_unit&.work_intent || latest_relevant_work_intent
        end
      end

      def latest_relevant_work_intent
        WorkIntent
          .where(state: %w[requested waiting])
          .where(relevant_work_intent_scope)
          .order(created_at: :desc, id: :desc)
          .first
      end

      def relevant_work_intent_scope
        table = WorkIntent.arel_table
        clauses = [
          table[:scope_type].eq("job").and(table[:scope_id].eq(@job.id))
        ]
        clauses << table[:scope_type].eq("epic").and(table[:scope_id].eq(@job.epic_id)) if @job.open? && @job.epic_id.present?

        clauses.reduce { |scope, clause| scope.or(clause) }
      end

      def intent_execution_status(intent)
        active_states = active_work_units_for_intent(intent).map(&:state)
        return "running" if active_states.include?("running")
        return "queued" if active_states.include?("queued")
        return "blocked" if active_states.include?("blocked")
        return "blocked" if intent.waiting?

        intent.state
      end

      def intent_execution_label(intent)
        blocked_unit = active_work_units_for_intent(intent).find(&:blocked?)
        return blocked_reason_label(blocked_unit.blocked_reason) if blocked_unit&.blocked_reason.present?

        nil
      end

      def active_work_units_for_intent(intent)
        @active_work_units_for_intent ||= {}
        @active_work_units_for_intent[intent.id] ||= WorkUnit
          .where(work_intent_id: intent.id, state: %w[queued blocked running])
          .select(:id, :work_intent_id, :state, :blocked_reason, :created_at)
          .order(created_at: :desc, id: :desc)
          .to_a
      end

      def intent_label(intent)
        work_definition_label(intent.kind)
      end

      def work_unit_label(unit)
        work_definition_label(unit.kind)
      end

      def workflow_attached_job_slug(workflow)
        return nil unless workflow&.job_id
        return @job.slug if workflow.job_id == @job.id

        workflow.job&.slug
      end

      def work_definition_label(kind)
        definition = WorkDefinitions.for(kind)
        definition.label
      rescue WorkDefinitions::UnknownKind, KeyError
        kind.to_s.humanize
      end

      def blocked_reason_label(reason)
        reason.to_s.humanize
      end

      def work_unit_members_for_job
        return [] if @job.closed?

        @work_unit_members_for_job ||= PerformanceLogging.phase("job_detail.work_units.query", job_id: @job.id) do
          WorkUnitMember
            .joins(:work_unit)
            .includes(work_unit: [ { workflow: [ :job, :steps ] }, :work_intent, :parent_work_unit, :preempted_by_work_unit ])
            .where(job_id: @job.id, work_units: { state: WorkUnits::Ownership::ACTIVE_STATES })
            .order(WorkUnits::Ownership.active_priority_order)
            .limit(50)
            .to_a
        end
      end

      def visible_affecting_job_ids
        @visible_affecting_job_ids ||= begin
          ids = work_unit_members_for_job.filter_map { |member| member.work_unit.workflow&.job_id }
          ids.concat(affecting_members_by_unit_id.values.flatten.map(&:job_id))
          Job.visible_to(@user).where(id: ids).pluck(:id).to_set
        end
      end

      def affecting_members_by_unit_id
        @affecting_members_by_unit_id ||= begin
          unit_ids = work_unit_members_for_job.map(&:work_unit_id)
          if unit_ids.empty?
            {}
          else
            ranked_member_ids = WorkUnitMember.joins(:job)
              .merge(Job.visible_to(@user))
              .where(work_unit_id: unit_ids)
              .where.not(job_id: @job.id)
              .select(
                "work_unit_members.id, ROW_NUMBER() OVER " \
                "(PARTITION BY work_unit_members.work_unit_id ORDER BY work_unit_members.id) AS syrus_member_rank"
              )

            bounded_member_ids = WorkUnitMember.from("(#{ranked_member_ids.to_sql}) ranked_work_unit_members")
              .where("syrus_member_rank <= ?", MAX_AFFECTING_MEMBERS)
              .select(:id)

            WorkUnitMember.where(id: bounded_member_ids)
              .includes(:job)
              .order(:work_unit_id, :id)
              .group_by(&:work_unit_id)
          end
        end
      end

      def affecting_member_counts_by_unit_id
        @affecting_member_counts_by_unit_id ||= begin
          unit_ids = work_unit_members_for_job.map(&:work_unit_id)
          if unit_ids.empty?
            {}
          else
            WorkUnitMember.joins(:job)
              .merge(Job.visible_to(@user))
              .where(work_unit_id: unit_ids)
              .where.not(job_id: @job.id)
              .group(:work_unit_id)
              .count
          end
        end
      end

      def visible_affecting_scopes(units)
        job_ids = units.filter_map { |unit| unit.scope_id if unit.scope_type == "job" }.uniq
        epic_ids = units.filter_map { |unit| unit.scope_id if unit.scope_type == "epic" }.uniq
        scopes = {}

        unless job_ids.empty?
          Job.visible_to(@user).where(id: job_ids).find_each do |job|
            scopes[[ "job", job.id ]] = job
          end
        end

        unless epic_ids.empty?
          Epic.accessible_to(@user).where(id: epic_ids).find_each do |epic|
            scopes[[ "epic", epic.id ]] = epic
          end
        end

        scopes
      end

      def affecting_workflow_navigation_pages(workflows)
        return {} if workflows.empty?

        workflow_ids = workflows.map(&:id).map { |id| Integer(id) }
        job_ids = workflows.map(&:job_id).compact.uniq.map { |id| Integer(id) }
        rows = ApplicationRecord.connection.select_all(<<~SQL.squish)
          SELECT id, syrus_workflow_rank
          FROM (
            SELECT
              workflows.id,
              ROW_NUMBER() OVER (
                PARTITION BY workflows.job_id
                ORDER BY workflows.created_at DESC, workflows.id DESC
              ) AS syrus_workflow_rank
            FROM workflows
            WHERE workflows.job_id IN (#{job_ids.join(",")})
          ) ranked_affecting_workflows
          WHERE id IN (#{workflow_ids.join(",")})
        SQL

        rows.to_h do |row|
          rank = row.fetch("syrus_workflow_rank").to_i
          [ row.fetch("id").to_i, ((rank - 1) / App::WorkflowNavigation::PER_PAGE) + 1 ]
        end
      end

      def affecting_workflows_fingerprint
        unit_ids = WorkUnitMember.joins(:work_unit)
          .where(job_id: @job.id, work_units: { state: WorkUnits::Ownership::ACTIVE_STATES })
          .limit(50).pluck(:work_unit_id)
        return "none" if unit_ids.empty?

        workflow_ids = WorkUnit.where(id: unit_ids).where.not(workflow_id: nil).pluck(:workflow_id)
        [
          WorkUnit.where(id: unit_ids).order(:id).pluck(:id, :updated_at)
            .map { |id, updated_at| [ id, updated_at&.to_f ] },
          Workflow.where(id: workflow_ids).pick(Arel.sql("COUNT(*)"), Arel.sql("SUM(entity_revision)")),
          Step.where(workflow_id: workflow_ids).pick(Arel.sql("COUNT(*)"), Arel.sql("SUM(entity_revision)")),
          Run.joins(:step).where(steps: { workflow_id: workflow_ids }).pick(Arel.sql("COUNT(*)"), Arel.sql("SUM(runs.entity_revision)"))
        ].join(":")
      end

      def current_work_unit_step_json(unit)
        workflow = unit.workflow
        return nil unless workflow

        steps = workflow.steps.sort_by { |candidate| [ candidate.position, candidate.id ] }
        step = steps.find(&:running?) || steps.find(&:blocked?) || steps.find(&:queued?)
        return nil unless step

        {
          id: step.id,
          kind: step.kind,
          display_name: step_display_name(step, workflow: workflow),
          state: step.state,
          position: step.position
        }
      end

      def workflow_json(workflow, navigation_page: nil)
        @workflow_json_by_id ||= {}
        return @workflow_json_by_id[workflow.id] if @workflow_json_by_id.key?(workflow.id)

        @workflow_json_by_id[workflow.id] = PerformanceLogging.phase("job_detail.workflow.serialize", job_id: @job.id, workflow_id: workflow.id) do
          steps = ordered_steps_for(workflow)
          latest_step = steps.last
          {
            id: workflow.id,
            entity_revision: workflow.entity_revision,
            slug: workflow.slug,
            path: workflow_navigation_path(workflow, page: navigation_page),
            trigger_kind: workflow.trigger_kind,
            agent_provider: workflow.agent_provider,
            planned_execution: workflow.planned_execution_json,
            provider_failover: App::ProviderFailoverPayload.for_workflow(workflow, configured_provider: @job.workflow_agent_provider),
            state: workflow.state,
            outcome_overrides: workflow_outcome_overrides_json(workflow),
            failure_count: workflow.failure_count,
            artifacts: @workflow_detail ? workflow_artifacts_json(workflow) : workflow_list_artifacts_json(workflow),
            cancellation: Workflows::CancellationAttribution.payload_for(workflow),
            cleaned_up_at: iso8601(workflow.cleaned_up_at),
            retry_available: workflow_retry_available?(workflow),
            started_at: iso8601(workflow.started_at),
            finished_at: iso8601(workflow.finished_at),
            created_at: iso8601(workflow.created_at),
            updated_at: iso8601(workflow.updated_at),
            dismissable: workflow.operator_dismissable?,
            blocked_reason_text: workflow.blocked_reason_text,
            failure_classification: workflow_failure_classification_json(workflow),
            steps_total: steps.size,
            steps_displayed: steps.size,
            steps_truncated: false,
            steps: PerformanceLogging.phase("job_detail.workflow.steps", job_id: @job.id, workflow_id: workflow.id, step_count: steps.size) do
              steps.map { |step| @workflow_detail ? step_json(step, workflow: workflow, latest_step: latest_step) : step_summary_json(step, workflow: workflow, latest_step: latest_step) }
            end
          }
        end
      end

      def workflow_outcome_overrides_json(workflow)
        workflow.workflow_outcome_overrides.select(&:consumed?).map do |override|
          {
            id: override.id,
            effective_state: override.effective_state,
            gate_kind: override.gate_kind,
            gate_identity: override.gate_identity,
            reason: override.reason,
            consumed_at: iso8601(override.consumed_at)
          }
        end
      end

      def step_summary_json(step, workflow:, latest_step:)
        projection = step_state_projection(step)
        {
          id: step.id,
          kind: step.kind,
          display_name: step_display_name(step, workflow: workflow),
          display_status: step_display_status(step, projection: projection),
          position: step.position,
          iteration: step.iteration,
          loop_id: step.loop_id,
          state: projection.visible_state,
          latest: step == latest_step,
          runs_total: run_counts_by_step_id.fetch(step.id, ordered_runs_for(step).size)
        }
      end

      def workflows_pagination_json
        total = total_workflows
        first_item = total.zero? ? 0 : ((workflows_page - 1) * WORKFLOWS_PER_PAGE) + 1
        last_item = [ workflows_page * WORKFLOWS_PER_PAGE, total ].min

        {
          page: workflows_page,
          per_page: WORKFLOWS_PER_PAGE,
          total_workflows: total,
          total_pages: total_workflow_pages,
          first_item: first_item,
          last_item: last_item,
          previous_path: workflows_page > 1 ? workflow_page_path(workflows_page - 1) : nil,
          next_path: workflows_page < total_workflow_pages ? workflow_page_path(workflows_page + 1) : nil
        }
      end

      def paginated_workflows
        @paginated_workflows ||= PerformanceLogging.phase("job_detail.workflows.query", job_id: @job.id, page: workflows_page) do
          workflows_scope
            .offset((workflows_page - 1) * WORKFLOWS_PER_PAGE)
            .limit(WORKFLOWS_PER_PAGE)
            .to_a
        end
      end

      def workflows_scope
        @job.workflows.preload(:workflow_artifact_values, :workflow_outcome_overrides).reorder(created_at: :desc, id: :desc)
      end

      def total_workflows
        PerformanceLogging.phase("job_detail.workflows.total", job_id: @job.id) { workflow_total_count }
      end

      def workflows_page
        @workflows_page ||= [ requested_workflows_page, total_workflow_pages ].min
      end

      def requested_workflows_page
        page = @params[:workflows_page].presence || @params["workflows_page"].presence || 1
        [ page.to_i, 1 ].max
      end

      def total_workflow_pages
        @total_workflow_pages ||= [ (total_workflows / WORKFLOWS_PER_PAGE.to_f).ceil, 1 ].max
      end

      def workflow_page_path(page)
        "#{job_path(@job)}?#{ { tab: "workflows", workflows_page: page }.to_query }"
      end

      def workflow_navigation_path(workflow, page: nil)
        unless workflow.job_id == @job.id
          query = { tab: "workflows" }
          page ||= workflow_navigation_page(workflow)
          query[:workflows_page] = page if page.to_i > 1

          return "#{job_path(workflow.job_id)}?#{query.to_query}#workflow-#{workflow.id}"
        end

        query = { tab: "workflows" }
        page ||= workflow_navigation_page(workflow)
        query[:workflows_page] = page if page.to_i > 1

        "#{job_path(@job)}?#{query.to_query}#workflow-#{workflow.id}"
      end

      def workflow_navigation_page(workflow)
        @workflow_navigation_page_by_id ||= {}
        @workflow_navigation_page_by_id[workflow.id] ||= PerformanceLogging.phase("job_detail.workflow.navigation_page", job_id: @job.id, workflow_id: workflow.id) do
          newer_count = Workflow
            .where(job_id: workflow.job_id || @job.id)
            .where(
              "created_at > :created_at OR (created_at = :created_at AND id > :id)",
              created_at: workflow.created_at,
              id: workflow.id
            )
            .count

          (newer_count / App::WorkflowNavigation::PER_PAGE) + 1
        end
      end

      def ordered_steps_for(workflow)
        steps_by_workflow_id.fetch(workflow.id, [])
      end

      def steps_by_workflow_id
        @steps_by_workflow_id ||= PerformanceLogging.phase("job_detail.workflow.steps.query", job_id: @job.id, workflow_count: serialized_workflows.size) do
          ids = visible_step_ids_by_workflow_id.keys
          next {} if ids.empty?
          step_ids = visible_step_ids_by_workflow_id.values.flatten
          next {} if step_ids.empty?

          # Ordered in Ruby: an ORDER BY across an id list cannot be served by
          # an index, so MySQL would filesort whole step rows.
          steps = Step
            .where(id: step_ids)
            .preload(:step_detail_values)
            .to_a
            .sort_by { |step| [ step.workflow_id, step.position, step.id ] }

          grouped = steps.group_by(&:workflow_id)
          ids.to_h do |workflow_id|
            [ workflow_id, grouped.fetch(workflow_id, []) ]
          end
        end
      end

      def serialized_workflows
        @serialized_workflows ||= paginated_workflows
      end

      def ordered_runs_for(step)
        runs_by_step_id.fetch(step.id, [])
      end

      def ordered_command_spans_for(run)
        command_spans_by_run_id.fetch(run.id, [])
      end

      def warnings_for(step)
        workflow_warnings_by_step_id.fetch(step.id, [])
      end

      def workflow_warnings_by_step_id
        @workflow_warnings_by_step_id ||= PerformanceLogging.phase("job_detail.workflow.warnings.query", job_id: @job.id, step_count: visible_step_ids.size) do
          ids = visible_step_ids
          next {} if ids.empty?

          WorkflowWarning.where(step_id: ids).order(:step_id, :created_at, :id).group_by(&:step_id)
        end
      end

      # Generic — driven entirely by kind/title/evidence/suggested_prompt so
      # new WorkflowWarning kinds render on the Job details page with zero
      # new backend or frontend code. See config/syrus_docs/workflow_warnings.md.
      def workflow_warning_json(warning)
        {
          id: warning.id,
          kind: warning.kind,
          severity: warning.severity,
          title: warning.redacted_title,
          evidence: warning.redacted_evidence,
          suggested_prompt: warning.redacted_suggested_prompt,
          state: warning.state,
          created_job_id: warning.created_job_id,
          created_at: iso8601(warning.created_at)
        }
      end

      def step_json(step, workflow:, latest_step:)
        PerformanceLogging.phase("job_detail.step.serialize", job_id: @job.id, workflow_id: workflow.id, step_id: step.id, kind: step.kind) do
          runs = ordered_runs_for(step)
          projection = step_state_projection(step, runs: runs)
          {
            id: step.id,
            entity_revision: step.entity_revision,
            kind: step.kind,
            agentic: step.agentic?,
            display_name: step_display_name(step, workflow: workflow),
            display_status: step_display_status(step, projection: projection),
            position: step.position,
            iteration: step.iteration,
            loop_id: step.loop_id,
            state: projection.visible_state,
            persisted_state: projection.drifted? ? step.state : nil,
            started_at: iso8601(step.started_at),
            finished_at: iso8601(step.finished_at),
            created_at: iso8601(step.created_at),
            updated_at: iso8601(step.updated_at),
            placement: step_placement_json(step, workflow: workflow),
            dependencies: step_dependencies_json(step, workflow: workflow),
            details: step_details_json(step),
            warnings: warnings_for(step).map { |warning| workflow_warning_json(warning) },
            latest: step == latest_step,
            runs_total: run_counts_by_step_id.fetch(step.id, runs.size),
            runs_displayed: runs.size,
            runs_truncated: run_counts_by_step_id.fetch(step.id, runs.size) > runs.size,
            runs: PerformanceLogging.phase("job_detail.step.runs", job_id: @job.id, workflow_id: workflow.id, step_id: step.id, run_count: runs.size) do
              runs.map { |run| run_json(run, workflow: workflow, step: step) }
            end
          }
        end
      end

      def step_display_name(step, workflow: step.workflow)
        return step.details.to_h["provider"].to_s.titleize if step.details.to_h["panel_member"] && step.details.to_h["provider"].present?
        return grader_display_name(step) if step.kind == "grader" || step.kind == "preflight_grader"
        return merge_train_land_label(workflow, after_rebase: false) if step.kind == "merge_train_land"
        return merge_train_land_label(workflow, after_rebase: true) if step.kind == "merge_train_land_after_rebase"

        Step::Kind.label_for(step.kind)
      end

      # Resolves a materialized grader Step's title using the display
      # precedence documented on SyrusYml::GradeStep: an explicit or
      # plugin/type-generated `display_name` (already resolved, and
      # project-label-prefixed where applicable, by RepoGradePlan/
      # TargetGraph::GradePlan) wins outright; otherwise falls back to
      # humanizing the machine id (e.g. "plugins-rails-rspec-focused" ->
      # "plugins/rails: RSpec Focused") from `target_label`
      # (`//package:grade/name`, always present on graders resolved through
      # TargetGraph::GradePlan or RepoGradePlan's synthesized fallback) since
      # it cleanly separates the owning package from the grader's own name --
      # the flattened `name` id has already dash-joined the two and can't be
      # split back apart. The exact `name`/`target_label` stay available
      # verbatim in the step's details for anyone who needs the machine id.
      def grader_display_name(step)
        details = step.details || {}
        explicit = details["display_name"].to_s.strip.presence
        return explicit if explicit

        match = details["target_label"].to_s.match(%r{\A//(?<package>[^:]*):(?<name>.+)\z})
        local_name = match && match[:name].delete_prefix("grade/")
        humanized = humanize_grader_segment(local_name.presence || details["name"] || details["command"])
        return "grader" if humanized.blank?

        package = match && match[:package].presence
        package ? "#{package}: #{humanized}" : humanized
      end

      def humanize_grader_segment(segment)
        segment.to_s.tr("-_", " ").split.map { |word| GRADER_NAME_WORD_OVERRIDES[word.downcase] || word.capitalize }.join(" ")
      end

      def merge_train_land_label(workflow, after_rebase:)
        bundle = workflow_work_unit_for(workflow)&.kind == "job_bundle"
        subject = bundle ? "job bundle" : "Epic"
        suffix = after_rebase ? " after rebase" : ""
        "Land #{subject}#{suffix}"
      end

      def workflow_work_unit_for(workflow)
        return nil unless workflow

        workflow_work_units_by_workflow_id[workflow.id]
      end

      def workflow_work_units_by_workflow_id
        @workflow_work_units_by_workflow_id ||= begin
          ids = serialized_workflows.map(&:id)
          ids.empty? ? {} : WorkUnit.where(workflow_id: ids).index_by(&:workflow_id)
        end
      end

      def step_display_status(step, projection: step_state_projection(step))
        return nil if step.queued? && ordered_runs_for(step).empty?
        return "warning" if accepted_grader_failure?(step)

        projection.visible_state
      end

      def accepted_grader_failure?(step)
        return false unless step.kind.in?(%w[grader preflight_grader])
        return true if step.details.to_h["accepted_failure"].present?

        accepted_grader_failure_artifacts(step.workflow).any? do |artifact|
          ids = Array(artifact["grader_step_ids"])
          names = Array(artifact["grader_names"] || artifact["failed_names"])
          ids.include?(step.id) || (ids.empty? && names.include?(step.details.to_h["name"]))
        end
      end

      def accepted_grader_failure_artifacts(workflow)
        @accepted_grader_failure_artifacts_by_workflow_id ||= {}
        @accepted_grader_failure_artifacts_by_workflow_id[workflow.id] ||= %w[
          inherited_main_branch_grader_failure
          main_concern_verified_grader_failure
          known_flaky_grader_failure
          isolated_repro_grader_failure
        ].filter_map { |key| workflow.artifact(key) }
      end

      def step_details_json(step)
        details = step.details
        return unless details.present?
        return details unless step.kind.in?(%w[grader preflight_grader])

        details.except(*GRADER_DETAIL_EXCLUDED_KEYS).presence
      end

      def current_projected_step(workflow)
        steps = ordered_steps_for(workflow)
        steps.find { |step| step_state_projection(step).visible_state == "running" } ||
          steps.find { |step| step_state_projection(step).visible_state == "queued" }
      end

      def step_state_projection(step, runs: ordered_runs_for(step))
        ::Steps::StateProjection.for(step, runs: runs, ordered: true)
      end

      def step_placement_json(step, workflow:)
        details = step.details.to_h
        latest_run = ordered_runs_for(step).max_by { |run| [ run.started_at || run.created_at || Time.zone.at(0), run.id || 0 ] }
        latest_admission = latest_admission_details_for(step, workflow: workflow, latest_run: latest_run)
        checkout = details["immutable_source_checkout"].is_a?(Hash) ? details["immutable_source_checkout"] : {}
        checkout_storage_key = checkout["worker_storage_key"].presence

        {
          policy: step.placement_policy,
          projected_target_label: details["projected_target_label"],
          projected_target_fingerprint: details["projected_target_fingerprint"],
          projected_resource_key: details["projected_resource_key"],
          source_snapshot: source_snapshot_json(details["source_snapshot"]),
          worker_hostname: checkout["worker_hostname"].presence || latest_run_worker_hostname(latest_run) || workflow.worker_hostname,
          worker_storage_key: checkout_storage_key || workflow.worker_storage_key,
          worker_key: checkout_storage_key ? "storage:#{checkout_storage_key}" : nil,
          prepare_cache: prepare_cache_json(details),
          admission: latest_admission
        }.compact
      end

      def step_dependencies_json(step, workflow:)
        dependencies = step.depends_on_step_ids
        dependents = dependent_step_ids_by_workflow_id.fetch(workflow.id, {}).fetch(step.id, [])
        barrier_dependencies = barrier_dependencies_for(step)

        {
          depends_on_step_ids: dependencies,
          dependent_step_ids: dependents,
          barrier_group: step.details.to_h["barrier_group"],
          barrier_labels: Array(step.details.to_h["barrier_labels"]).presence,
          barrier_progress: barrier_dependencies ? barrier_progress_json(barrier_dependencies) : nil
        }.compact
      end

      def barrier_dependencies_for(step)
        dependencies = step.depends_on_step_ids
        return nil if dependencies.empty?

        return nil unless %w[grader_collect preflight_grader_collect].include?(step.kind)

        steps_by_workflow_id.fetch(step.workflow_id, []).select { |candidate| dependencies.include?(candidate.id) }
      end

      def barrier_progress_json(dependencies)
        counts = dependencies.each_with_object(Hash.new(0)) do |dependency, memo|
          state = accepted_grader_failure?(dependency) ? "warning" : dependency.visible_state
          memo[state] += 1
        end
        {
          total: dependencies.size,
          completed: dependencies.count(&:terminal?),
          queued: counts["queued"],
          running: counts["running"],
          succeeded: counts["succeeded"],
          failed: counts["failed"],
          warning: counts["warning"],
          cancelled: counts["cancelled"],
          skipped: counts["skipped"]
        }
      end

      def source_snapshot_json(value)
        snapshot = value.is_a?(Hash) ? value : nil
        return nil unless snapshot

        snapshot.slice("id", "source_sha", "source_ref", "tree_sha", "fingerprint")
      end

      def prepare_cache_json(details)
        value = details["prepare_cache"] || details["checkout_cache"] || details.dig("immutable_source_checkout", "cache")
        return nil unless value.is_a?(Hash)

        value.slice("status", "hit", "key", "source", "reason")
      end

      # Only a Run that is still queued is held up by its deferral; the artifact
      # outlives the Run it describes, so a started or terminal Run reports none.
      def latest_admission_details_for(step, workflow:, latest_run: nil)
        admission = admission_artifacts_for(workflow).find { |candidate| admission_applies_to_step?(candidate, step) }
        return nil unless admission

        named_run = ordered_runs_for(step).find { |run| run.id == admission["run_id"].to_i } || latest_run
        return nil unless named_run&.queued?

        admission.slice(
          "reason", "action", "retry_at", "worker_key", "worker_hostname", "worker_storage_key", "hostname",
          "step_id", "run_id", "resource_guard_binding_terms", "routed_queue", "queue_name", "deferral_count"
        )
      end

      def admission_artifacts_for(workflow)
        [
          workflow.artifact("run_host_admission")
        ].select { |value| value.is_a?(Hash) }
      end

      def admission_applies_to_step?(admission, step)
        step_id = admission["step_id"].presence
        return step_id.to_i == step.id if step_id

        run_id = admission["run_id"].presence
        return false unless run_id

        ordered_runs_for(step).any? { |run| run.id == run_id.to_i }
      end

      def latest_run_worker_hostname(run)
        return nil unless run

        active_processes_by_run_id[run.id]&.hostname ||
          ordered_command_spans_for(run).reverse.find { |span| span.hostname.present? }&.hostname
      end

      def run_json(run, workflow:, step:)
        session = agent_session_summary_for(run)
        command_spans = PerformanceLogging.phase("job_detail.run.command_spans", job_id: @job.id, run_id: run.id) do
          ordered_command_spans_for(run).map { |span| command_span_json(span) }
        end
        agent_diff_bytes = projected_byte_size(run, "agent_diff")
        step_agent_diff_bytes = projected_byte_size(run, "step_agent_diff")
        {
          id: run.id,
          entity_revision: run.entity_revision,
          state: run.state,
          trigger_kind: run.trigger_kind,
          agent_provider: run.agent_provider,
          agent_outcome: run.agent_outcome,
          cancellation: Workflows::CancellationAttribution.run_payload(run, step: step),
          agent_turns: run.agent_turns,
          agent_pr_title: run.agent_pr_title,
          agent_summary: run.agent_summary,
          parent_session_id: run.parent_session_id,
          skill_source: run.skill_source,
          skill_resolved_path: run.skill_resolved_path,
          skill_resolved_class: run.skill_resolved_class,
          head_sha: run.head_sha,
          iteration: run.iteration,
          started_at: iso8601(run.started_at),
          last_heartbeat_at: iso8601(run.last_heartbeat_at),
          finished_at: iso8601(run.finished_at),
          created_at: iso8601(run.created_at),
          queued_at: iso8601(run.created_at),
          updated_at: iso8601(run.updated_at),
          cost_usd: run.cost_usd&.to_f,
          input_tokens: run.input_tokens,
          output_tokens: run.output_tokens,
          cache_creation_input_tokens: run.cache_creation_input_tokens,
          cache_read_input_tokens: run.cache_read_input_tokens,
          agent_diff_present: agent_diff_bytes.positive?,
          agent_diff_bytes: agent_diff_bytes,
          step_agent_diff_present: step_agent_diff_bytes.positive?,
          step_agent_diff_bytes: step_agent_diff_bytes,
          step_diff_matches_diff: step_diff_matches_diff?(run),
          job_log_count: job_log_stats.fetch(run.id, EMPTY_JOB_LOG_STATS)[:count],
          rate_limited: job_log_stats.fetch(run.id, EMPTY_JOB_LOG_STATS)[:rate_limited],
          failure_classification: failure_classification_json(run.run_failure_classification),
          run_diagnostic: run_diagnostic_json(run.run_diagnostic),
          health_snapshots: latest_health_snapshot_for(run).then { |snapshot| snapshot ? [ health_snapshot_json(snapshot) ] : [] },
          active_process: active_process_json(run),
          command_spans_total: command_span_counts_by_run_id.fetch(run.id, command_spans.size),
          command_spans_displayed: command_spans.size,
          command_spans_truncated: command_span_counts_by_run_id.fetch(run.id, command_spans.size) > command_spans.size,
          command_spans: command_spans,
          agent_session: agent_session_json(session),
          can_stop: run.may_cancel?,
          can_diagnose: run.queued? || run.running?,
          can_resume: %w[failed cancelled].include?(run.state) && session.present? && !job_has_active_runtime_work?,
          grade_log_available: app_grade_log_path(run, workflow: workflow, step: step).present?,
          test_failure_summary: test_failure_summary_json(run, step)
        }
      end

      def active_process_json(run)
        process = active_processes_by_run_id[run.id]
        return unless process

        {
          id: process.id,
          kind: process.kind,
          command: process.redacted_command,
          workdir: process.workdir,
          hostname: process.hostname,
          pid: process.pid,
          started_at: iso8601(process.started_at),
          last_heartbeat_at: iso8601(process.last_chunk_at),
          wall_timeout_s: process.wall_timeout_s,
          silent_timeout_s: process.silent_timeout_s
        }
      end

      def command_span_json(span)
        {
          id: span.id,
          spawned_process_id: span.spawned_process_id,
          sequence: span.sequence,
          name: span.name,
          command_excerpt: CommandRedactor.redact(span.command_excerpt),
          started_at: iso8601(span.started_at),
          finished_at: iso8601(span.finished_at),
          duration_ms: span.duration_ms,
          duration_s: span.duration_s,
          exit_status: span.exit_status,
          outcome: span.outcome,
          hostname: span.hostname,
          metadata: CommandRedactor.redact_value(span.metadata)
        }
      end

      def workflow_list_artifacts_json(workflow)
        workflow_artifacts_json(workflow).except("typed_artifacts", "pr_body", "summary", "test_plan", "coverage")
      end

      def workflow_failure_classification_json(workflow)
        failure_classification_json(workflow_failure_classifications_by_workflow_id[workflow.id])
      end

      def workflow_artifacts_json(workflow)
        artifacts = workflow.artifacts
        return artifacts unless artifacts.is_a?(Hash)

        safe = artifacts.slice(
          "adversarial_review_iterations",
          "coworker_review_iterations",
          "security_review_iterations",
          "visual_review_iterations",
          "auto_rebase_reason",
          "auto_rebase_result",
          "branch_divergence",
          "branch_divergence_recovery",
          "branch_divergence_recovery_error",
          "branch_divergence_recovery_pending",
          "chat_feedback",
          "detected_plugins",
          "feedback_source",
          "no_pr_reason",
          "pr_body",
          "pr_title",
          "summary",
          "test_plan"
        )
        %w[adversarial_review_iterations coworker_review_iterations security_review_iterations].each do |key|
          if safe.key?(key)
            safe[key] = ReviewEvidence::ArtifactPresentation.call(
              safe[key], evidence_by_id: review_evidence_by_id, user: @user
            )
            safe[key] = add_review_repair_responses(safe[key], workflow)
          end
        end
        safe["coverage"] = coverage_artifact_json(artifacts["coverage"]) if artifacts["coverage"].is_a?(Hash)
        safe["typed_artifacts"] = TypedArtifactRenderer.enrich(artifacts["typed_artifacts"]) if artifacts["typed_artifacts"].is_a?(Array)
        safe
      end

      def hydrate_queue_wait(workflows)
        queued_ids = workflows.flat_map do |workflow|
          workflow.fetch(:steps).flat_map do |step|
            step.fetch(:runs).filter_map { |run| run[:id] if run[:state] == "queued" }
          end
        end
        return workflows if queued_ids.empty?

        runs_by_id = Run.includes(step: :workflow).where(id: queued_ids).index_by(&:id)
        workflows.deep_dup.each do |workflow|
          workflow.fetch(:steps).each do |step|
            step.fetch(:runs).each do |run|
              next unless run[:state] == "queued"

              queued_run = runs_by_id[run[:id]]
              run[:queue_wait] = RunQueueDiagnosis.call(queued_run) if queued_run
            end
          end
        end
      end

      def review_evidence_by_id
        @review_evidence_by_id ||= begin
          ids = serialized_workflows.flat_map do |workflow|
            %w[adversarial_review_iterations coworker_review_iterations security_review_iterations].flat_map do |key|
              ReviewEvidence::ArtifactPresentation.evidence_ids(workflow.artifact(key))
            end
          end
          ReviewEvidence.where(id: ids).includes(:run, :reviewer).index_by(&:id)
        end
      end

      def add_review_repair_responses(entries, workflow)
        steps = steps_by_workflow_id.fetch(workflow.id, [])
        Array(entries).map do |entry|
          next entry unless entry.is_a?(Hash) && entry["verdict"] == "needs_work"

          review_step = steps.find { |step| step.id == entry["step_id"].to_i }
          repair_step = steps.find do |step|
            step.loop_id.present? && step.loop_id == review_step&.loop_id &&
              step.iteration == review_step.iteration + 1 && step.agentic? && !Step::Kind.review_gate_for(step.kind)
          end
          repair_run = repair_step && ordered_runs_for(repair_step).max_by(&:id)
          entry.merge("repair_response" => repair_run&.agent_summary).compact
        end
      end

      def coverage_artifact_json(coverage)
        coverage.slice(
          "coverage_unavailable",
          "files",
          "hit_map_attached",
          "pr_delta",
          "projects",
          "sources_status",
          "summary",
          "threshold_miss",
          "threshold_miss_details"
        )
      end

      def visible_run_ids
        @visible_run_ids ||= serialized_workflows.flat_map do |workflow|
          ordered_steps_for(workflow).flat_map { |step| ordered_runs_for(step).map(&:id) }
        end.compact
      end

      def visible_step_ids
        @visible_step_ids ||= serialized_workflows.flat_map do |workflow|
          ordered_steps_for(workflow).map(&:id)
        end.compact
      end

      def visible_step_ids_by_workflow_id
        @visible_step_ids_by_workflow_id ||= PerformanceLogging.phase("job_detail.workflow.step_ids.query", job_id: @job.id, workflow_count: serialized_workflows.size) do
          ids = serialized_workflows.map { |workflow| Integer(workflow.id) }
          next {} if ids.empty?

          rows = ApplicationRecord.connection.select_all(<<~SQL.squish)
            SELECT id, workflow_id
            FROM steps
            WHERE steps.workflow_id IN (#{ids.join(",")})
          SQL

          rows.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |row, grouped|
            grouped[row.fetch("workflow_id").to_i] << row.fetch("id").to_i
          end
        end
      end

      def runs_by_step_id
        @runs_by_step_id ||= PerformanceLogging.phase("job_detail.workflow.runs.query", job_id: @job.id, step_count: visible_step_ids.size) do
          ids = visible_step_ids
          next {} if ids.empty?
          run_ids = visible_run_ids_by_step_id.values.flatten
          next {} if run_ids.empty?

          Run
            .where(id: run_ids)
            .select(
              :id,
              :entity_revision,
              :job_id,
              :step_id,
              :state,
              :trigger_kind,
              :agent_provider,
              :agent_outcome,
              :agent_turns,
              :agent_pr_title,
              :agent_summary,
              :parent_session_id,
              :skill_source,
              :skill_resolved_path,
              :skill_resolved_class,
              :head_sha,
              :iteration,
              :started_at,
              :last_heartbeat_at,
              :finished_at,
              :created_at,
              :updated_at,
              :cost_usd,
              :input_tokens,
              :output_tokens,
              :cache_creation_input_tokens,
              :cache_read_input_tokens,
              Arel.sql("COALESCE(#{RunDiff.byte_length_sql(:agent_diff)}, 0) AS agent_diff_byte_size"),
              Arel.sql("COALESCE(#{RunDiff.byte_length_sql(:step_agent_diff)}, 0) AS step_agent_diff_byte_size"),
              Arel.sql("#{RunDiff.step_diff_matches_diff_sql} AS step_diff_matches_diff")
            )
            .includes(:run_diagnostic, :run_failure_classification)
            .order(:step_id, :created_at, :id)
            .group_by(&:step_id)
        end
      end

      def run_counts_by_step_id
        @run_counts_by_step_id ||= begin
          visible_run_ids_by_step_id
          @run_counts_by_step_id_from_visible_query || {}
        end
      end

      def visible_run_ids_by_step_id
        @visible_run_ids_by_step_id ||= PerformanceLogging.phase("job_detail.workflow.run_ids.query", job_id: @job.id, step_count: visible_step_ids.size, run_limit: MAX_RUNS_PER_STEP) do
          ids = visible_step_ids.map { |id| Integer(id) }
          if ids.empty?
            @run_counts_by_step_id_from_visible_query = {}
            next {}
          end

          rows = ApplicationRecord.connection.select_all(<<~SQL.squish)
            SELECT id, step_id, step_run_count
            FROM (
              SELECT
                runs.id,
                runs.step_id,
                runs.state,
                COUNT(*) OVER (PARTITION BY runs.step_id) AS step_run_count,
                ROW_NUMBER() OVER (
                  PARTITION BY runs.step_id
                  ORDER BY runs.created_at DESC, runs.id DESC
                ) AS syrus_run_rank
              FROM runs
              WHERE runs.step_id IN (#{ids.join(",")})
            ) ranked_runs
            WHERE ranked_runs.syrus_run_rank <= #{MAX_RUNS_PER_STEP}
               OR ranked_runs.state IN (#{ACTIVE_RUN_STATES.map { |state| ApplicationRecord.connection.quote(state) }.join(",")})
          SQL

          @run_counts_by_step_id_from_visible_query = rows.each_with_object({}) do |row, counts|
            step_id = row.fetch("step_id").to_i
            counts[step_id] ||= row.fetch("step_run_count").to_i
          end

          rows.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |row, grouped|
            grouped[row.fetch("step_id").to_i] << row.fetch("id").to_i
          end
        end
      end

      def latest_health_snapshot_for(run)
        latest_health_snapshots_by_run_id[run.id]
      end

      def latest_health_snapshots_by_run_id
        @latest_health_snapshots_by_run_id ||= begin
          ids = visible_run_ids
          if ids.empty?
            {}
          else
            latest_ids = RunHealthSnapshot.where(run_id: ids).group(:run_id).maximum(:id).values
            latest_ids.empty? ? {} : RunHealthSnapshot.where(id: latest_ids).index_by(&:run_id)
          end
        end
      end

      def active_processes_by_run_id
        @active_processes_by_run_id ||= begin
          ids = visible_run_ids
          if ids.empty?
            {}
          else
            SpawnedProcess.where(run_id: ids, finished_at: nil)
                          .order(:run_id, started_at: :asc, id: :asc)
                          .each_with_object({}) { |process, memo| memo[process.run_id] = process }
          end
        end
      end

      def command_spans_by_run_id
        @command_spans_by_run_id ||= begin
          run_ids = visible_run_ids
          if run_ids.empty?
            {}
          else
            span_ids = visible_command_span_ids_by_run_id.values.flatten
            span_ids.empty? ? {} : CommandSpan
              .where(id: span_ids)
              .select(
                :id,
                :run_id,
                :job_id,
                :workflow_id,
                :step_id,
                :spawned_process_id,
                :sequence,
                :name,
                :command_excerpt,
                :started_at,
                :finished_at,
                :duration_ms,
                :exit_status,
                :outcome,
                :hostname,
                :metadata
              )
              .order(:run_id, :sequence, :id)
              .group_by(&:run_id)
          end
        end
      end

      def command_span_counts_by_run_id
        @command_span_counts_by_run_id ||= begin
          visible_command_span_ids_by_run_id
          @command_span_counts_by_run_id_from_visible_query || {}
        end
      end

      def visible_command_span_ids_by_run_id
        @visible_command_span_ids_by_run_id ||= PerformanceLogging.phase("job_detail.workflow.command_span_ids.query", job_id: @job.id, run_count: visible_run_ids.size, span_limit: MAX_COMMAND_SPANS_PER_RUN) do
          ids = visible_run_ids.map { |id| Integer(id) }
          if ids.empty?
            @command_span_counts_by_run_id_from_visible_query = {}
            next {}
          end

          rows = ApplicationRecord.connection.select_all(<<~SQL.squish)
            SELECT id, run_id, run_command_span_count
            FROM (
              SELECT
                command_spans.id,
                command_spans.run_id,
                COUNT(*) OVER (PARTITION BY command_spans.run_id) AS run_command_span_count,
                ROW_NUMBER() OVER (
                  PARTITION BY command_spans.run_id
                  ORDER BY command_spans.sequence DESC, command_spans.id DESC
                ) AS syrus_command_span_rank
              FROM command_spans
              WHERE command_spans.run_id IN (#{ids.join(",")})
            ) ranked_command_spans
            WHERE ranked_command_spans.syrus_command_span_rank <= #{MAX_COMMAND_SPANS_PER_RUN}
          SQL

          @command_span_counts_by_run_id_from_visible_query = rows.each_with_object({}) do |row, counts|
            run_id = row.fetch("run_id").to_i
            counts[run_id] ||= row.fetch("run_command_span_count").to_i
          end

          rows.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |row, grouped|
            grouped[row.fetch("run_id").to_i] << row.fetch("id").to_i
          end
        end
      end

      def dependent_step_ids_by_workflow_id
        @dependent_step_ids_by_workflow_id ||= ordered_steps_for_serialized_workflows.each_with_object({}) do |step, by_workflow|
          Array(step.depends_on_ids).each do |dependency_id|
            workflow_dependents = by_workflow[step.workflow_id] ||= Hash.new { |hash, key| hash[key] = [] }
            workflow_dependents[dependency_id.to_i] << step.id
          end
        end
      end

      def ordered_steps_for_serialized_workflows
        @ordered_steps_for_serialized_workflows ||= serialized_workflows.flat_map { |workflow| ordered_steps_for(workflow) }
      end

      def agent_session_summary_for(run)
        agent_session_summaries_by_run_id[run.id]
      end

      def agent_session_summaries_by_run_id
        @agent_session_summaries_by_run_id ||= begin
          ids = visible_run_ids
          if ids.empty?
            {}
          else
            ProviderSession
              .where(run_id: ids)
              .pluck(
                :run_id,
                :session_id,
                :provider,
                :transcript_pruned
              )
              .to_h do |run_id, session_id, provider, transcript_pruned|
                [
                  run_id,
                  AgentSessionSummary.new(
                    session_id: session_id,
                    provider: provider,
                    transcript_pruned: ActiveModel::Type::Boolean.new.cast(transcript_pruned),
                    transcript_bytes: nil,
                    transcript_lines: nil
                  )
                ]
              end
          end
        end
      end

      def workflow_retry_available?(workflow)
        return false unless workflow.failed? && workflow.cleaned_up_at.nil? && workflow.id == latest_workflow_id

        failed_step = RetryFailedStepEnqueuer.failed_step_for(workflow)
        failed_step.present? && RetryFailedStepEnqueuer.resumable?(workflow:, failed_step:)
      end

      def latest_workflow_id
        @latest_workflow_id ||= @job.workflows.maximum(:id)
      end

      def job_has_active_runtime_work?
        return @job_has_active_runtime_work if defined?(@job_has_active_runtime_work)

        @job_has_active_runtime_work = PerformanceLogging.phase("job_detail.job.active_runtime_work", job_id: @job.id) { @job.active_runtime_work? }
      end

      EMPTY_JOB_LOG_STATS = { count: 0, rate_limited: false }.freeze

      def job_log_stats
        @job_log_stats ||= begin
          ids = visible_run_ids
          if ids.empty?
            {}
          else
            JobLog
              .where(run_id: ids)
              .group(:run_id)
              .pluck(
                :run_id,
                Arel.sql("MAX(sequence)"),
                Arel.sql("MAX(CASE WHEN kind = 'rate_limited' THEN 1 ELSE 0 END)")
              )
              .to_h do |run_id, max_sequence, rate_limited|
                [
                  run_id,
                  {
                    count: max_sequence.to_i + 1,
                    rate_limited: rate_limited.to_i.positive?
                  }
                ]
              end
          end
        end
      end

      def workflow_failure_classifications_by_workflow_id
        @workflow_failure_classifications_by_workflow_id ||= begin
          workflow_ids = serialized_workflows.map { |workflow| Integer(workflow.id) }
          if workflow_ids.empty?
            {}
          else
            rows = ApplicationRecord.connection.select_all(<<~SQL.squish)
              SELECT workflow_id, id
              FROM (
                SELECT
                  steps.workflow_id,
                  runs.id,
                  ROW_NUMBER() OVER (
                    PARTITION BY steps.workflow_id
                    ORDER BY COALESCE(runs.finished_at, runs.updated_at, runs.created_at) DESC, runs.id DESC
                  ) AS syrus_failure_rank
                FROM runs
                INNER JOIN steps ON steps.id = runs.step_id
                WHERE runs.state = 'failed'
                  AND steps.workflow_id IN (#{workflow_ids.join(",")})
              ) ranked_failed_runs
              WHERE ranked_failed_runs.syrus_failure_rank = 1
            SQL

            run_ids_by_workflow_id = rows.to_h do |row|
              [ row.fetch("workflow_id").to_i, row.fetch("id").to_i ]
            end

            classifications = RunFailureClassification.where(run_id: run_ids_by_workflow_id.values).index_by(&:run_id)
            run_ids_by_workflow_id.transform_values { |run_id| classifications[run_id] }.compact
          end
        end
      end

      def projected_byte_size(run, column)
        attribute = column == "step_agent_diff" ? "step_agent_diff_byte_size" : "agent_diff_byte_size"
        value = run.read_attribute(attribute)
        value.to_i
      rescue ActiveModel::MissingAttributeError
        run.public_send(column)&.bytesize || 0
      end

      # Computed in SQL (see runs_by_step_id) so the full diff text never has
      # to be loaded into memory just to tell the UI whether "Step diff"
      # would be a duplicate of "Diff" -- true on a first implement run,
      # where the step diff and the whole-branch diff cover the same commits.
      def step_diff_matches_diff?(run)
        value = run.read_attribute(:step_diff_matches_diff)
        ActiveModel::Type::Boolean.new.cast(value)
      rescue ActiveModel::MissingAttributeError
        run.agent_diff.present? && run.agent_diff == run.step_agent_diff
      end

      def failure_classification_json(classification)
        return unless classification

        payload = {
          id: classification.id,
          classification: classification.classification,
          confidence: classification.confidence&.to_f,
          retryable: classification.retryable,
          reason: classification.reason,
          diagnostic_summary: classification.diagnostic_summary,
          classified_at: iso8601(classification.classified_at)
        }
        payload[:classifier_inputs] = classification.classifier_inputs if @user.admin?
        payload
      end

      def run_diagnostic_json(diagnostic)
        return unless diagnostic

        base = {
          id: diagnostic.id,
          present: true,
          created_at: iso8601(diagnostic.created_at)
        }
        return base unless @user.admin?

        base.merge(
          error_class: diagnostic.error_class,
          error_message: diagnostic.error_message,
          error_backtrace: diagnostic.error_backtrace,
          repo_snapshot: diagnostic.repo_snapshot,
          git_snapshot: diagnostic.git_snapshot,
          environment_snapshot: diagnostic.environment_snapshot
        )
      end

      def health_snapshot_json(snapshot)
        {
          id: snapshot.id,
          health_status: snapshot.health_status,
          hint: snapshot.hint,
          run_state: snapshot.run_state,
          heartbeat_age_seconds: snapshot.heartbeat_age_seconds,
          last_log_at: iso8601(snapshot.last_log_at),
          log_count: snapshot.log_count,
          agent_turns: snapshot.agent_turns,
          agent_diff_bytes: snapshot.agent_diff_bytes,
          head_sha: snapshot.head_sha,
          sq_job_state: snapshot.sq_job_state,
          worktree_exists: snapshot.worktree_exists,
          claude_process_running: snapshot.claude_process_running,
          branch_on_origin: snapshot.branch_on_origin,
          mcp_sidecar_alive: snapshot.mcp_sidecar_alive,
          last_log_preview: snapshot.last_log_preview,
          worktree_git_status: snapshot.worktree_git_status,
          worktree_recent_commits: snapshot.worktree_recent_commits,
          sq_error_class: snapshot.sq_error_class,
          sq_error_message: snapshot.sq_error_message,
          sq_error_backtrace: snapshot.sq_error_backtrace,
          claude_process_info: snapshot.claude_process_info,
          created_at: iso8601(snapshot.created_at)
        }
      end

      def agent_session_json(session)
        return unless session

        {
          session_id: session.session_id,
          provider: session.provider,
          transcript_pruned: session.transcript_pruned,
          transcript_bytes: session.transcript_bytes,
          transcript_lines: session.transcript_lines
        }
      end

      def app_grade_log_path(run, workflow:, step: nil)
        step ||= run.step
        name = grader_output_name(step)
        return if name.blank?

        query = { name: name, workflow_id: workflow.id }.compact.to_query
        path = "/api/v1/app/jobs/#{run.job_id || @job.id}/runs/#{run.id}/grade_log"
        query.present? ? "#{path}?#{query}" : path
      end

      # Bounded failed-test summary for the run card, sourced from whichever
      # :test_evidence provider is registered (Test Insights, when enabled) --
      # nil for a passing run, a non-grader step, or a grader whose output
      # wasn't test-shaped (nothing to summarize rather than a guess).
      def test_failure_summary_json(run, step)
        return nil unless run.state == "failed"

        name = grader_output_name(step)
        return nil if name.blank?

        TestEvidenceLookup.failed_test_summary_for(run, name)&.merge(test_failure_adjudication_json(step))
      end

      def test_failure_adjudication_json(step)
        details = step.details.to_h
        accepted = details["accepted_failure"].to_h
        base_retry = details["base_retry_result"].to_h

        {
          "accepted_failure_reason" => accepted["reason"],
          "base_retry_status" => if base_retry.present?
            base_retry["status"] || base_retry["outcome"] || "completed"
                                 elsif details["failures"] == "allow_inherited"
            "unavailable"
                                 else
            "not_configured"
                                 end
        }
      end

      def grader_output_name(step)
        return nil unless step&.kind.in?(%w[grade grader])

        step.details.is_a?(Hash) ? step.details["name"] : nil
      end
    end
  end
end
