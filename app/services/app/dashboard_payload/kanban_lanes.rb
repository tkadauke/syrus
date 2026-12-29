module App
  class DashboardPayload
    module KanbanLanes
      extend ActiveSupport::Concern

      # Kanban lane computation extracted from DashboardPayload: building the
      # per-subject lane payloads (jobs/epics/workflows), mapping records into
      # their visible lanes, and resolving the kanban page limit. Mixed back in,
      # so it reads the same @user/@params, the JOB_KANBAN_LANES / WORKFLOW_DONE_STATES
      # / KANBAN_* constants, and the filtered_*_scope + *_json helpers via ancestry.

      def lanes_json
        return [] unless view == "kanban"

        @lanes_json ||= PerformanceLogging.phase("dashboard_kanban_lanes", subject: subject, limit: kanban_limit) do
          case subject
          when "job"
            job_lanes_json
          when "workflow"
            workflow_lanes_json
          else
            epic_lanes_json
          end
        end
      end

      def job_lanes_json
        visible_lanes = user.dashboard_visible_kanban_lanes(:jobs)
        lane_defs = JOB_KANBAN_LANES.filter_map do |key|
          { key: key, title: I18n.t("api.dashboard.lanes.#{key}") } if visible_lanes.include?(key)
        end
        records_by_lane = lane_defs.to_h { |lane| [ lane.fetch(:key), [] ] }
        records = PerformanceLogging.phase("dashboard_kanban_jobs.query", lanes: visible_lanes.join(","), limit: kanban_limit) do
          job_kanban_candidate_scope(visible_lanes)
            .preload(:epic, dependencies: [ :depends_on_epic, { depends_on_job: :deployment_stage_statuses } ])
            .order(created_at: :desc, id: :desc)
            .to_a
        end

        @dependency_gates = DashboardDependencyGates.new(records, details: true)
        records.each do |job|
          lane = job_kanban_lane_for(job, visible_lanes)
          records_by_lane[lane] << job if lane && records_by_lane.key?(lane)
        end

        PerformanceLogging.phase("dashboard_kanban_jobs.serialize", count: records.size) do
          selected_records = lane_defs.flat_map do |lane|
            paginated_kanban_records(lane.fetch(:key), records_by_lane.fetch(lane.fetch(:key)))
          end
          ActiveRecord::Associations::Preloader.new(
            records: selected_records,
            associations: [
              :repository,
              :user,
              :owner_user,
              :claimed_by_user,
              :tags,
              :pr_links,
              :deployment_stage_statuses,
              { dependencies: [ :depends_on_epic, { depends_on_job: :deployment_stage_statuses } ] },
              { chat_proposals: [ :chat_session, :message_anchors ] },
              { epic: { chat_proposals: [ :chat_session, :message_anchors ] } }
            ]
          ).call
          preload_epic_job_counts(selected_records)
          preload_job_runtime_state(selected_records)

          lane_defs.map do |lane|
            lane_key = lane.fetch(:key)
            lane_records = records_by_lane.fetch(lane_key)
            paginated_records = paginated_kanban_records(lane_key, lane_records)
            lane_json(
              lane_key,
              lane.fetch(:title),
              paginated_records.map { |job| job_json(job) },
              total_count: lane_records.size,
              offset: kanban_offset_for(lane_key)
            )
          end
        end
      end

      def epic_lanes_json
        lanes = user.dashboard_visible_kanban_lanes(:epics)

        PerformanceLogging.phase("dashboard_kanban_epics.serialize", lanes: lanes.join(","), limit: kanban_limit) do
          lanes.map do |lane|
            offset = kanban_offset_for(lane)
            scope = filtered_epics_scope.where(state: lane)
            total_count = scope.count
            records = PerformanceLogging.phase("dashboard_kanban_epics.query", lane: lane, offset: offset, limit: kanban_limit) do
              scope
                .includes(
                  :owner,
                  :repository,
                  :owner_user,
                  dependencies: [ :depends_on_epic, { depends_on_job: :deployment_stage_statuses }, :unresolved_chat_proposal ]
                )
                .order(updated_at: :desc, id: :desc)
                .offset(offset)
                .limit(kanban_limit)
                .to_a
            end

            preload_epic_dashboard_job_stats(records)
            lane_json(lane, I18n.t("api.dashboard.lanes.#{lane}"), records.map { |epic| epic_json(epic) }, total_count: total_count, offset: offset)
          end
        end
      end

      def workflow_lanes_json
        lanes = user.dashboard_visible_kanban_lanes(:workflows)
        records_by_lane = lanes.to_h { |lane| [ lane, [] ] }
        records = PerformanceLogging.phase("dashboard_kanban_workflows.query", lanes: lanes.join(","), limit: kanban_limit) do
          filtered_workflows_scope
            .where(state: workflow_kanban_candidate_states(lanes))
            .includes(job: [ :repository, :user, :owner_user ])
            .order(created_at: :desc, id: :desc)
            .to_a
        end
        preload_workflow_step_counts(records)

        records.each do |workflow|
          lane = workflow_kanban_column_for(workflow, lanes)
          records_by_lane[lane] << workflow if lane && records_by_lane.key?(lane)
        end

        PerformanceLogging.phase("dashboard_kanban_workflows.serialize", count: records.size) do
          lanes.map do |lane|
            lane_records = records_by_lane.fetch(lane)
            offset = kanban_offset_for(lane)
            paginated_records = paginated_kanban_records(lane, lane_records)
            lane_json(
              lane,
              I18n.t("api.dashboard.lanes.#{lane}"),
              paginated_records.map { |workflow| workflow_json(workflow) },
              total_count: lane_records.size,
              offset: offset
            )
          end
        end
      end

      def lane_json(key, title, items, total_count: items.size, offset: 0)
        loaded_count = offset + items.size
        {
          key: key,
          title: title,
          count: total_count,
          total_count: total_count,
          loaded_count: loaded_count,
          has_more: loaded_count < total_count,
          next_offset: loaded_count,
          items: items
        }
      end

      def job_kanban_candidate_states(lanes)
        states = []
        states << "backlog" if lanes.include?("backlog")
        states.concat(%w[triaging blocked_by_epic queued]) if lanes.include?("queued")
        states << "running" if lanes.include?("running")
        states.concat(%w[implemented closed]) if lanes.include?("succeeded")
        states.concat(%w[approved landing]) if lanes.include?("landing")
        states.concat(%w[failed closed]) if lanes.include?("failed")
        states.concat(%w[triaging blocked_by_epic queued running implemented failed approved landing]) if lanes.include?("blocked")
        states.uniq
      end

      def job_kanban_candidate_scope(lanes)
        states = job_kanban_candidate_states(lanes)
        return filtered_jobs_scope.none if states.empty?
        return filtered_jobs_scope.where(state: states) unless states.include?("closed")

        open_state_scope = filtered_jobs_scope.where(state: states - [ "closed" ])
        closed_scope = job_kanban_closed_candidate_scope(lanes)
        return closed_scope if (states - [ "closed" ]).empty?

        open_state_scope.or(closed_scope)
      end

      def job_kanban_closed_candidate_scope(lanes)
        scope = filtered_jobs_scope.where(state: "closed")
        wants_succeeded = lanes.include?("succeeded")
        wants_failed = lanes.include?("failed")
        return scope if wants_succeeded == wants_failed
        return scope.where(closure_reason: Job::SUCCESSFUL_CLOSURE_REASONS) if wants_succeeded

        unsuccessful = scope.where.not(closure_reason: Job::SUCCESSFUL_CLOSURE_REASONS)
        unsuccessful.or(scope.where(closure_reason: nil))
      end

      def job_kanban_lane_for(job, visible_lanes)
        candidates = []
        candidates << "backlog" if job.backlog? && Filters::Chips::Jobs::JobType.user_kinds.include?(job.kind)
        candidates << "landing" if job.approved? || job.landing?
        candidates << "failed" if job.failed? || (job.closed? && !job.dependency_succeeded?)
        candidates << "running" if job.running?
        candidates << "blocked" if job_blocked_for_kanban?(job)
        candidates << "succeeded" if job.implemented? || job.dependency_succeeded?
        candidates << "queued" if job.triaging? || job.queued? || job.blocked_by_epic?
        candidates.find { |lane| visible_lanes.include?(lane) }
      end

      def job_blocked_for_kanban?(job)
        return false unless job.open?

        job.pr_mergeable == false || @dependency_gates.unmet(job).any?
      end

      def workflow_kanban_candidate_states(lanes)
        states = []
        states << "queued" if lanes.include?("queued")
        states << "running" if lanes.include?("running")
        states.concat(WORKFLOW_DONE_STATES) if lanes.include?("done")
        states << "succeeded" if lanes.include?("succeeded")
        states << "failed" if lanes.include?("failed")
        states.uniq
      end

      def workflow_kanban_column_for(workflow, lanes)
        case workflow.state
        when "queued", "running"
          workflow.state
        when "succeeded"
          lanes.include?("succeeded") ? "succeeded" : "done"
        when "failed"
          lanes.include?("failed") ? "failed" : "done"
        else
          "done" if WORKFLOW_DONE_STATES.include?(workflow.state)
        end
      end

      def kanban_limit
        requested_limit = Integer(params[:kanban_limit], exception: false)
        return requested_limit if KANBAN_LIMIT_OPTIONS.include?(requested_limit)

        KANBAN_PER_PAGE
      end

      def paginated_kanban_records(lane, records)
        records.slice(kanban_offset_for(lane), kanban_limit) || []
      end

      def kanban_offset_for(lane)
        return 0 unless lane == params[:kanban_lane].to_s

        [ Integer(params[:kanban_offset], exception: false).to_i, 0 ].max
      end
    end
  end
end
