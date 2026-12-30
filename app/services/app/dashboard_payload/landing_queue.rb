module App
  class DashboardPayload
    module LandingQueue
      extend ActiveSupport::Concern

      # Landing-queue payloads extracted from DashboardPayload: the queue chrome
      # and rows JSON, the per-request snapshot memoization, and the blocked-reason
      # / position / blocker-entry lookups. Mixed back in via ActiveSupport::Concern,
      # so it reads the same @user/@params and the *_json + scope helpers via ancestry.

      def landing_queue_json
        json = {
          visible: landing_queue_visible?,
          paused: user.landing_paused?,
          toggle_path: "/api/v1/app/dashboard/landing_pause"
        }
        if landing_queue_visible?
          json[:entries] = landing_queue_entries_json
          status = landing_queue_status_json
          json[:status] = status if status.present?
        end
        json
      end

      def landing_queue_visible?
        subject == "job" && active_smart_folder&.attention_preset == "landing_queue"
      end

      def blocked_folder_visible?
        subject == "job" && active_smart_folder&.attention_preset == "blocked"
      end

      def ensure_landing_queue_snapshot!
        return if @landing_queue_snapshot_checked

        @landing_queue_snapshot_checked = true
        candidates = jobs_base_scope.where(state: %w[ approved landing ])
        return unless candidates.where(landing_queue_cached_at: nil).exists?

        LandingQueueProcessorJob.perform_later
      end

      def landing_queue_position_for(job)
        job.landing_queue_entry_position if landing_queue_visible?
      end

      def landing_queue_blocked_reason_for(job)
        return unless landing_queue_visible?

        return nil if active_landing_lock_wait_reason_for(job)

        reason = job.landing_queue_blocked_reason.presence
        return nil if normal_landing_queue_wait_reason?(reason)

        visible_landing_reason(reason) || merge_train_start_blocked_reason_text_for(job) || landing_state_drift_reason_for(job)
      end

      def landing_queue_wait_reason_for(job)
        return unless landing_queue_visible?

        reason = job.landing_queue_blocked_reason.presence
        if normal_landing_queue_wait_reason?(reason)
          return { key: "waiting_active_epic_merge_train" } if merge_train_wait_reason?(reason) && merge_train_active_for?(job)

          return reason
        end
        lock_wait_reason = active_landing_lock_wait_reason_for(job)
        return lock_wait_reason if lock_wait_reason
        return nil if merge_train_start_blocked_reason_for(job)

        merge_train_wait_reason_for(job)
      end

      # CI checks can name a sibling, and a cached stack parent may no longer
      # have a dependency edge. Check the identifier regardless of reason key.
      def cached_prerequisite_id(reason)
        return unless reason.is_a?(Hash)

        reason.dig("params", "slug").to_s[/\AJOB-(\d+)\z/, 1]&.to_i
      end

      def cached_epic_number(reason)
        return unless reason.is_a?(Hash) && reason["key"] == "waiting_epic_to_complete"

        Integer(reason.dig("params", "number"), exception: false)
      end

      def visible_landing_reason(reason)
        id = cached_prerequisite_id(reason)
        return { key: "waiting_on_dependency" } if id && !@visible_prerequisite_job_ids.include?(id)

        number = cached_epic_number(reason)
        return { key: "waiting_epic_release" } if number && !@visible_cached_epic_numbers.include?(number)

        reason
      end

      def blocked_reason_for(job)
        return unless blocked_folder_visible?

        if job.landing_queue_blocked_reason.present? && !normal_landing_queue_wait_reason?(job.landing_queue_blocked_reason)
          return visible_landing_reason(job.landing_queue_blocked_reason)
        end
        return { key: "pr_not_mergeable" } if job.pr_mergeable == false

        gate = @dependency_gates.unmet(job).first
        return { key: "waiting_for_combined_branch" } if gate == :fan_in
        return unless gate
        return { key: "waiting_for_epic_release", params: { slug: job.epic.slug } } if gate == job.epic

        if (epic = gate.depends_on_epic)
          return { key: "waiting_epic_release" } unless active_repo_ids.include?(epic.repository_id)

          return { key: "waiting_on_epic", params: { slug: epic.slug } }
        end
        if gate.pending?
          return { key: "waiting_epic_release" } unless gate.respond_to?(:unresolved_slug)

          return { key: "waiting_for_resolution", params: { slug: gate.unresolved_slug } }
        end

        parent = gate.depends_on_job
        return { key: "waiting_on_dependency" } unless @visible_prerequisite_job_ids.include?(parent.id)

        slug = parent.slug
        # Whole-Epic success requires completion even when a Job could stack on an implementation.
        if gate.is_a?(EpicDependency) && gate.satisfaction_mode == "success"
          key = parent.failed? || parent.closed? ? "prerequisite_failed" : "waiting_to_merge"
          return { key: key, params: { slug: slug } }
        end
        return deployment_blocked_reason(gate, slug) if gate.satisfaction_mode == "deployment_stage"
        return { key: "waiting_for_landing", params: { slug: slug } } if gate.satisfaction_mode == "landed"
        return { key: "waiting_for_closure", params: { slug: slug } } if gate.satisfaction_mode == "closed"

        { key: success_blocked_reason(job, parent), params: { slug: slug } }
      end

      def success_blocked_reason(job, parent)
        return "prerequisite_failed" if parent.failed? || parent.closed?
        if @dependency_gates.landing?(job)
          return "waiting_for_approval" if job.epic_id && job.epic_id == parent.epic_id

          return "waiting_to_merge"
        end
        return "waiting_for_approval" if parent.approval_withdrawn?
        return "waiting_to_merge" if parent.approved? || parent.landing?
        return "waiting_for_implementation" unless parent.implemented?
        return "dependency_missing_branch" if parent.branch_name.blank?
        return "dependency_missing_pr" if parent.pr_number.blank?

        "dependency_missing_head"
      end

      def deployment_blocked_reason(dependency, slug)
        params = { slug: slug, stage: dependency.required_deployment_stage_name }
        latest = App::DependencyGatePayload.for(dependency)[:latest_deployment_stage]
        params[:latest_stage] = latest[:label] || latest[:name] if latest
        { key: "waiting_for_deployment_stage", params: params.compact }
      end

      def landing_queue_entry_key_for(job)
        if landing_queue_visible?
          job.landing_queue_entry_key.presence || "job:#{job.id}"
        end
      end

      NORMAL_LANDING_QUEUE_WAIT_REASON_KEYS = %w[
        waiting_active_epic_merge_train
        waiting_active_merge_train
        waiting_epic_merge_train
        waiting_epicless_bundle
        blocked_by_active_landing_unit
        waiting_rebase_slot
      ].freeze

      def normal_landing_queue_wait_reason?(reason)
        return false unless reason.respond_to?(:to_h)

        hash = reason.to_h
        NORMAL_LANDING_QUEUE_WAIT_REASON_KEYS.include?((hash["key"] || hash[:key]).to_s)
      end

      def merge_train_wait_reason?(reason)
        hash = reason.to_h
        (hash["key"] || hash[:key]).to_s == "waiting_epic_merge_train"
      end

      def merge_train_start_blocked_reason_text_for(job)
        reason = merge_train_start_blocked_reason_for(job)
        "Merge train queued: #{display_start_blocked_reason(reason)}" if reason
      end

      def merge_train_wait_reason_for(job)
        return unless job.epic_id.present?

        return { key: "waiting_active_epic_merge_train" } if merge_train_active_for?(job)

        dispatcher_blocker = merge_train_dispatcher_blocker_for(job)
        "Merge train queued: #{dispatcher_blocker}" if dispatcher_blocker.present?
      end

      def active_landing_lock_wait_reason_for(job)
        active_landing_lock_wait_reasons_by_job_id[job.id]
      end

      def active_landing_lock_wait_reasons_by_job_id
        @active_landing_lock_wait_reasons_by_job_id ||= begin
          job_ids = current_landing_queue_jobs.map(&:id)
          if job_ids.empty?
            {}
          else
            active_landing_lock_wait_reasons_for(job_ids)
          end
        end
      end

      def active_landing_lock_wait_reasons_for(job_ids)
        memberships = WorkUnitMember
          .joins(:work_unit)
          .where(job_id: job_ids, work_units: { state: "blocked", blocked_reason: WorkUnits::Gates::ActiveWorkLock::REASON, kind: WorkDefinitions.landing_lock_kinds })
          .includes(:work_unit)
          .order(Arel.sql("work_units.id"))
          .to_a
        return {} if memberships.empty?

        owner_kinds = active_work_lock_owner_kinds(memberships.map(&:work_unit).uniq)
        memberships.each_with_object({}) do |membership, reasons|
          unit = membership.work_unit
          blocked_definition = work_definition_for_kind(unit.kind)
          owner_definition = work_definition_for_kind(owner_kinds[unit.id])
          reasons[membership.job_id] ||= blocked_definition.active_work_lock_wait_reason(owner_definition: owner_definition)
        end
      end

      def active_work_lock_owner_kinds(units)
        owner_unit_ids = units.filter_map { |unit| unit.blocked_details.to_h["work_unit_id"].presence&.to_i }.uniq
        owner_workflow_ids = units.filter_map { |unit| unit.blocked_details.to_h["workflow_id"].presence&.to_i }.uniq
        kinds_by_owner_unit_id = owner_unit_ids.empty? ? {} : WorkUnit.where(id: owner_unit_ids).pluck(:id, :kind).to_h
        kinds_by_owner_workflow_id = owner_workflow_ids.empty? ? {} : WorkUnit.where(workflow_id: owner_workflow_ids).pluck(:workflow_id, :kind).to_h

        units.each_with_object({}) do |unit, map|
          details = unit.blocked_details.to_h
          map[unit.id] = kinds_by_owner_unit_id[details["work_unit_id"].to_i] || kinds_by_owner_workflow_id[details["workflow_id"].to_i]
        end
      end

      def work_definition_for_kind(kind)
        WorkDefinitions.for(kind)
      rescue WorkDefinitions::UnknownKind
        WorkDefinitions::Base.new
      end

      def landing_state_drift_reason_for(job)
        return unless job.landing?
        return if active_workflow_for_landing_queue_job?(job)

        "Landing state drift: no active workflow"
      end

      def landing_queue_status_json
        jobs = current_landing_queue_jobs
        return nil if jobs.empty?

        front_jobs = landing_queue_front_jobs(jobs)
        return landing_queue_paused_status(front_jobs) if user.landing_paused?

        inconsistent = landing_queue_inconsistent_active_attempt(front_jobs)
        return inconsistent if inconsistent

        blocked_unit = landing_queue_blocked_work_unit(front_jobs)
        return landing_queue_blocked_work_unit_status(blocked_unit, front_jobs) if blocked_unit

        active_unit = landing_queue_active_work_unit(front_jobs)
        if active_unit&.workflow && Workflow::TriggerKind::ACTIVE_STATES.include?(active_unit.workflow.state)
          return landing_queue_active_grader_status(active_unit, front_jobs)
        end

        failed_workflow = landing_queue_recent_failed_workflow(front_jobs)
        return landing_queue_failed_workflow_status(failed_workflow, front_jobs) if failed_workflow

        return nil if active_landing_work_for_visible_queue?

        normal_wait = landing_queue_normal_wait_status(front_jobs)
        return normal_wait if normal_wait

        drift_job = front_jobs.find { |job| landing_state_drift_reason_for(job).present? }
        return landing_queue_drift_status(drift_job) if drift_job

        first_job = front_jobs.first
        if first_job && landing_queue_front_entry_position(front_jobs).present? && !active_unit
          return landing_queue_idle_status(first_job)
        end

        nil
      end

      def merge_train_start_blocked_reason_for(job)
        merge_train_workflow_data_by_epic_id.dig(job.epic_id, :start_blocked_reason)
      end

      def merge_train_active_for?(job)
        merge_train_workflow_data_by_epic_id.dig(job.epic_id, :active) || active_merge_train_ids_by_epic_id.key?(job.epic_id)
      end

      def merge_train_dispatcher_blocker_for(job)
        merge_train_dispatcher_blockers_by_epic_id[job.epic_id]
      end

      def active_workflow_for_landing_queue_job?(job)
        active_workflow_job_ids.include?(job.id) || merge_train_active_for?(job)
      end

      def display_start_blocked_reason(reason)
        reason.to_s.tr("_", " ")
      end

      def merge_train_workflow_data_by_epic_id
        @merge_train_workflow_data_by_epic_id ||= begin
          epic_ids = landing_queue_epic_ids
          if epic_ids.empty?
            {}
          else
            merge_train_work_unit_data_by_epic_id(epic_ids)
          end
        end
      end

      def merge_train_work_unit_data_by_epic_id(epic_ids)
        active_merge_train_work_units_by_epic_id(epic_ids)
          .values
          .flatten
          .uniq(&:id)
          .sort_by { |unit| [ unit.created_at || Time.at(0), unit.id || 0 ] }
          .reverse
          .each_with_object({}) do |unit, map|
            epic_ids_for_unit(unit, allowed_epic_ids: epic_ids).each do |epic_id|
              data = (map[epic_id] ||= {})
              data[:active] = true
              data[:start_blocked_reason] ||= unit.blocked_reason if unit.blocked?
              data[:start_blocked_reason] ||= WorkUnits::StartBlock.for(unit.workflow).reason if unit.workflow&.queued?
            end
          end
      end

      def active_merge_train_work_units_by_epic_id(epic_ids)
        allowed_ids = Array(epic_ids).map(&:to_i).select(&:positive?)
        return {} if allowed_ids.empty?

        epic_scoped_ids = WorkUnit
          .where(kind: WorkDefinitions.for("merge_train").kind, scope_type: "epic", scope_id: allowed_ids, state: WorkUnits::Ownership::ACTIVE_STATES)
          .select(:id)
        member_scoped_ids = WorkUnit
          .joins(work_unit_members: :job)
          .where(kind: WorkDefinitions.for("merge_train").kind, state: WorkUnits::Ownership::ACTIVE_STATES, jobs: { epic_id: allowed_ids })
          .select(:id)

        WorkUnit
          .where(id: epic_scoped_ids)
          .or(WorkUnit.where(id: member_scoped_ids))
          .includes(:workflow, work_unit_members: :job)
          .each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |unit, map|
            epic_ids_for_unit(unit, allowed_epic_ids: allowed_ids).each { |epic_id| map[epic_id] << unit }
          end
      end

      def epic_ids_for_unit(unit, allowed_epic_ids:)
        ids = []
        ids << unit.scope_id if unit.scope_type == "epic"
        ids.concat(unit.work_unit_members.map { |member| member.job&.epic_id })
        ids.compact.map(&:to_i).select { |epic_id| allowed_epic_ids.include?(epic_id) }.uniq
      end

      def active_merge_train_ids_by_epic_id
        @active_merge_train_ids_by_epic_id ||= begin
          epic_ids = landing_queue_epic_ids
          epic_ids.empty? ? {} : MergeTrain.active.where(epic_id: epic_ids).pluck(:epic_id, :id).to_h
        end
      end

      def merge_train_dispatcher_blockers_by_epic_id
        @merge_train_dispatcher_blockers_by_epic_id ||= begin
          epic_ids = landing_queue_epic_ids
          epics = epic_ids.empty? ? [] : Epic.where(id: epic_ids).includes(:repository)
          epics.each_with_object({}) do |epic, map|
            reason = MergeTrainDispatcher.blocker_reason(epic)
            map[epic.id] = reason if reason.present?
          end
        end
      end

      def active_workflow_job_ids
        @active_workflow_job_ids ||= begin
          job_ids = current_landing_queue_jobs.map(&:id)
          WorkUnits::Ownership.active_job_ids(job_ids)
        end
      end

      def active_landing_work_for_visible_queue?
        repository_ids = current_landing_queue_jobs.filter_map(&:repository_id).uniq
        return false if repository_ids.empty?

        WorkUnit
          .joins(:workflow)
          .where(repository_id: repository_ids, kind: WorkDefinitions.landing_lock_kinds, state: WorkUnits::Ownership::ACTIVE_STATES)
          .where(workflows: { state: Workflow::TriggerKind::ACTIVE_STATES })
          .exists?
      end

      def landing_queue_front_jobs(jobs)
        positioned = jobs.select { |job| job.landing_queue_entry_position.present? }
        sorted = (positioned.presence || jobs).sort_by { |job| [ job.landing_queue_entry_position || Float::INFINITY, job.approved_at || job.created_at || Time.at(0), job.id ] }
        first = sorted.first
        return [] unless first

        key = first.landing_queue_entry_key.presence || "job:#{first.id}"
        sorted.select { |job| (job.landing_queue_entry_key.presence || "job:#{job.id}") == key }
      end

      def landing_queue_front_entry_position(jobs)
        jobs.filter_map(&:landing_queue_entry_position).min
      end

      def landing_queue_active_work_unit(jobs)
        landing_queue_active_work_units(jobs).find { |unit| unit.running? || unit.queued? } ||
          landing_queue_active_work_units(jobs).first
      end

      def landing_queue_blocked_work_unit(jobs)
        landing_queue_active_work_units(jobs).find(&:blocked?)
      end

      def landing_queue_active_work_units(jobs)
        ids = Array(jobs).map(&:id)
        return [] if ids.empty?

        @landing_queue_active_work_units_by_job_ids ||= {}
        cache_key = ids.sort.join(",")
        @landing_queue_active_work_units_by_job_ids[cache_key] ||= WorkUnitMember
          .joins(:work_unit)
          .where(job_id: ids, work_units: { state: WorkUnits::Ownership::ACTIVE_STATES, kind: WorkDefinitions.landing_lock_kinds })
          .includes(work_unit: :workflow)
          .order(WorkUnits::Ownership.active_priority_order)
          .map(&:work_unit)
          .uniq
      end

      def landing_queue_inconsistent_active_attempt(jobs)
        unit = landing_queue_active_work_units(jobs).find { |candidate| candidate.workflow&.failed? || candidate.workflow&.cancelled? }
        return unless unit&.workflow

        workflow = unit.workflow
        {
          tone: "danger",
          title: "Landing queue is wedged on #{landing_queue_unit_label(jobs)}.",
          summary: "#{workflow.slug} is #{workflow.state}, but #{unit_label(unit)} is still #{unit.state}. The reconciler should clean this up; retry or cancel the landing attempt if it does not.",
          links: landing_queue_status_links(jobs, workflow)
        }
      end

      def landing_queue_recent_failed_workflow(jobs)
        ids = Array(jobs).map(&:id)
        return if ids.empty?

        Workflow
          .where(job_id: ids, trigger_kind: WorkDefinitions.landing_workflow_kinds, state: %w[ failed cancelled ])
          .order(created_at: :desc, id: :desc)
          .includes(:job)
          .first
      end

      def landing_queue_paused_status(jobs)
        {
          tone: "warning",
          title: "Landing queue is paused.",
          summary: "#{landing_queue_unit_label(jobs)} is waiting because the landing queue is manually paused.",
          links: landing_queue_status_links(jobs)
        }
      end

      def landing_queue_blocked_work_unit_status(unit, jobs)
        reason = display_start_blocked_reason(unit.blocked_reason.presence || "blocked")
        summary = "#{unit_label(unit)} is blocked by #{reason}."
        summary += " It will be checked again at #{unit.blocked_until.iso8601}." if unit.blocked_until.present?
        {
          tone: "warning",
          title: "Landing queue is waiting on #{landing_queue_unit_label(jobs)}.",
          summary: summary,
          links: landing_queue_status_links(jobs, unit.workflow)
        }
      end

      def landing_queue_active_grader_status(unit, jobs)
        workflow = unit.workflow
        collector = latest_grader_collector_for(workflow)
        return unless collector

        dependencies = collector.depends_on_step_ids
        return if dependencies.empty?

        grader_steps = workflow.steps.where(id: dependencies).includes(:runs).to_a
        progress = grader_barrier_progress(grader_steps)
        return unless suspicious_grader_barrier?(collector, progress)

        detail = grader_barrier_detail(progress)
        tone = progress.fetch(:stale_running).positive? || progress.fetch(:cancelled).positive? ? "danger" : "warning"
        {
          tone: tone,
          title: "Landing queue is waiting on #{landing_queue_unit_label(jobs)} graders.",
          summary: "#{workflow.slug} is at #{failed_step_label(collector)}: #{detail}.",
          links: landing_queue_status_links(jobs, workflow)
        }
      end

      def landing_queue_failed_workflow_status(workflow, jobs)
        failed_step = workflow.steps.where(state: "failed").order(:position).first
        detail = failed_step ? "#{failed_step_label(failed_step)} failed" : "the workflow failed without a failed Step"

        {
          tone: "danger",
          title: "Landing queue is stopped on #{landing_queue_unit_label(jobs)}.",
          summary: "#{workflow.slug} #{workflow.state}: #{detail}. Retry the failed step or retry landing after reviewing the workflow output.",
          links: landing_queue_status_links(jobs, workflow)
        }
      end

      def landing_queue_drift_status(job)
        {
          tone: "danger",
          title: "Landing queue state drift detected.",
          summary: "#{job.slug} is marked landing, but no active landing workflow owns it. The reconciler should return it to the queue; retry landing if it remains stuck.",
          links: landing_queue_status_links([ job ])
        }
      end

      def latest_grader_collector_for(workflow)
        workflow.steps
          .where(kind: %w[grader_collect preflight_grader_collect])
          .reorder(position: :desc, id: :desc)
          .first
      end

      def grader_barrier_progress(grader_steps)
        counts = grader_steps.each_with_object(Hash.new(0)) { |step, memo| memo[step.visible_state] += 1 }
        failed_names = grader_steps.select(&:failed?).filter_map { |step| step.details.to_h["name"].presence }
        stale_running = grader_steps.count { |step| step.running? && step.runs.any? { |run| running_run_stale?(run) } }

        {
          total: grader_steps.size,
          completed: grader_steps.count(&:terminal?),
          queued: counts["queued"],
          running: counts["running"],
          succeeded: counts["succeeded"],
          failed: counts["failed"],
          cancelled: counts["cancelled"],
          stale_running: stale_running,
          failed_names: failed_names
        }
      end

      def suspicious_grader_barrier?(collector, progress)
        progress.fetch(:failed).positive? ||
          progress.fetch(:cancelled).positive? ||
          progress.fetch(:stale_running).positive? ||
          collector.created_at < WorkEngine::Reconciler::QUEUE_STARVATION_AFTER.ago
      end

      def grader_barrier_detail(progress)
        parts = [
          "#{progress.fetch(:completed)}/#{progress.fetch(:total)} complete",
          "#{progress.fetch(:running)} running",
          "#{progress.fetch(:queued)} queued"
        ]
        parts << "#{progress.fetch(:failed)} failed (#{progress.fetch(:failed_names).join(', ')})" if progress.fetch(:failed).positive?
        parts << "#{progress.fetch(:cancelled)} cancelled" if progress.fetch(:cancelled).positive?
        parts << "#{progress.fetch(:stale_running)} stale running" if progress.fetch(:stale_running).positive?
        parts.join(", ")
      end

      def running_run_stale?(run)
        return false unless run.running?

        cutoff = Run::STALE_HEARTBEAT_THRESHOLD.ago
        timestamp = run.last_heartbeat_at || run.started_at
        timestamp.present? && timestamp < cutoff
      end

      # An approved Epic member waiting on siblings that are still being
      # implemented is an ordinary wait, not a dispatch about to happen.
      EPIC_SIBLINGS_WAIT_KEY = "waiting_epic_siblings".freeze

      def landing_queue_normal_wait_status(jobs)
        reason = jobs.map { |job| job.landing_queue_blocked_reason.presence }.find { |candidate| normal_landing_queue_wait_reason?(candidate) }
        return landing_queue_epic_siblings_wait_status(jobs) if reason.nil?

        key = (reason.to_h["key"] || reason.to_h[:key]).to_s
        blocker_count = jobs.flat_map { |job| Array(job.landing_queue_blocker_job_ids) }.uniq.size
        title =
          case key
          when "waiting_epic_merge_train"
            "Landing queue is waiting for an Epic merge-train."
          when "waiting_epicless_bundle"
            "Landing queue is waiting for a Job bundle."
          when LandingQueueProcessor::REBASE_SLOT_WAIT_KEY
            "Landing queue is waiting for a rebase slot."
          else
            "Landing queue is waiting."
          end
        summary =
          case key
          when "waiting_epic_merge_train"
            "#{landing_queue_unit_label(jobs)} is approved, but its Epic is not ready to land yet."
          when "waiting_epicless_bundle"
            "#{landing_queue_unit_label(jobs)} is approved, but its Job bundle is not ready to land yet."
          when LandingQueueProcessor::REBASE_SLOT_WAIT_KEY
            params = reason.to_h["params"] || reason.to_h[:params] || {}
            "#{landing_queue_unit_label(jobs)} is approved, but its PR needs a rebase and every rebase slot in the " \
              "repository is in use (#{params['held'] || params[:held]}/#{params['cap'] || params[:cap]}); it rebases once one frees up."
          else
            "#{landing_queue_unit_label(jobs)} is approved, but this landing unit is not ready to land yet."
          end
        summary += " #{blocker_count} #{'blocker'.pluralize(blocker_count)} remain." if blocker_count.positive?

        {
          tone: "warning",
          title: title,
          summary: summary,
          links: landing_queue_status_links(jobs)
        }
      end

      def landing_queue_epic_siblings_wait_status(jobs)
        waiting = jobs.select do |job|
          reason = job.landing_queue_blocked_reason.to_h
          (reason["key"] || reason[:key]).to_s == EPIC_SIBLINGS_WAIT_KEY
        end
        return if waiting.empty?

        unfinished = waiting.flat_map { |job| Array(job.landing_queue_blocker_job_ids) }.uniq.size
        {
          tone: "warning",
          title: "Landing queue is waiting for an Epic merge-train.",
          summary: "#{landing_queue_unit_label(waiting)} is approved, but #{unfinished} Epic #{'member'.pluralize(unfinished)} " \
                   "#{unfinished == 1 ? 'is' : 'are'} still unfinished. The Epic lands as one merge train once every member is approved.",
          links: landing_queue_status_links(waiting)
        }
      end

      def landing_queue_idle_status(job)
        {
          tone: "warning",
          title: "Landing queue is waiting to dispatch.",
          summary: "#{job.slug} is first in line, but there is no active landing workflow yet. The landing processor or reconciler should pick it up shortly.",
          links: landing_queue_status_links([ job ])
        }
      end

      def landing_queue_status_links(jobs, workflow = nil)
        primary_job = workflow&.job || jobs.first
        links = []
        links << { label: primary_job.slug, path: "/jobs/#{primary_job.id}" } if primary_job
        links << { label: workflow.slug, path: "/jobs/#{workflow.job_id}?tab=workflows#workflow-#{workflow.id}" } if workflow
        links
      end

      def landing_queue_unit_label(jobs)
        jobs = Array(jobs)
        return "the first landing unit" if jobs.empty?
        return jobs.first.slug if jobs.one?

        "#{jobs.first.slug} and #{jobs.size - 1} more"
      end

      def unit_label(unit)
        "WU-#{unit.id}"
      end

      def failed_step_label(step)
        Step::Kind.label_for(step.kind)
      rescue ArgumentError
        step.kind.to_s.tr("_", " ")
      end

      def landing_queue_epic_ids
        @landing_queue_epic_ids ||= current_landing_queue_jobs.filter_map(&:epic_id).uniq
      end

      def landing_queue_entries
        return [] unless landing_queue_visible?

        @landing_queue_entries ||= current_landing_queue_jobs.group_by { |job| job.landing_queue_entry_key.presence || "job:#{job.id}" }
      end

      def landing_queue_entries_json
        blocker_jobs_by_id = landing_queue_blocker_jobs_by_id
        preload_blocker_membership_counts(blocker_jobs_by_id.values)
        blocker_statuses = dashboard_statuses_for(blocker_jobs_by_id.values)
        bundle_job_counts = landing_queue_bundle_job_counts(blocker_jobs_by_id.values)

        landing_queue_entries.map do |key, jobs|
          blocker_ids = jobs.flat_map { |job| Array(job.landing_queue_blocker_job_ids) }.uniq
          blockers = blocker_ids.filter_map { |id| blocker_jobs_by_id[id] }
          job_ids = jobs.map(&:id)
          # Cached dependency edges can outlive access to a blocker.
          visible_ids = (job_ids + blockers.map(&:id)).to_set & @visible_prerequisite_job_ids
          edges = jobs.flat_map { |job| Array(job.landing_queue_dependency_edges) }.uniq
          {
            key: key,
            position: jobs.filter_map(&:landing_queue_entry_position).min,
            job_ids: job_ids,
            blocker_jobs: blockers.map do |job|
              landing_queue_blocker_job_json(job, key, bundle_job_counts, blocker_statuses.fetch(job.id))
            end,
            dependency_edges: edges.select do |edge|
              visible_ids.include?(edge["from_job_id"] || edge[:from_job_id]) &&
                visible_ids.include?(edge["to_job_id"] || edge[:to_job_id])
            end
          }
        end
      end

      # Blockers can come from repositories outside the current page.
      def preload_blocker_membership_counts(blockers)
        counts = @job_runtime_repository_membership_counts_by_repo_id ||= {}
        missing = blockers.map(&:repository_id).uniq - counts.keys
        return if missing.empty?

        sizes = RepositoryMembership.where(repository_id: missing).group(:repository_id).count
        missing.each { |id| counts[id] = sizes.fetch(id, 0) }
      end

      # Blocker jobs are loaded outside the paginated current-page scope, so a
      # blocker's own bundle size can't be read off `landing_queue_entries`
      # (which only covers jobs on the current page). `landing_queue_entry_key`
      # is cached directly on the Job row by LandingQueueProcessor, so one
      # grouped count query gives every blocker's bundle size without N+1s.
      def landing_queue_bundle_job_counts(jobs)
        keys = jobs.filter_map { |job| job.landing_queue_entry_key if job.landing_queue_entry_key.to_s.start_with?("job_bundle:") }.uniq
        return {} if keys.empty?

        accessible_jobs_scope.where(landing_queue_entry_key: keys).group(:landing_queue_entry_key).count
      end

      def current_landing_queue_jobs
        current_result if @current_jobs.nil?
        @current_jobs || []
      end

      def landing_queue_blocker_jobs_by_id
        ids = current_landing_queue_jobs.flat_map { |job| Array(job.landing_queue_blocker_job_ids) }.uniq
        return {} if ids.empty?

        accessible_jobs_scope.where(id: ids).with_latest_workflow_snapshot.includes(:epic, :repository).index_by(&:id)
      end

      def landing_queue_blocker_job_json(job, entry_key, bundle_job_counts, status)
        json = {
          id: job.id,
          title: job.issue_title.presence || job.slug,
          job_path: "/jobs/#{job.id}",
          state: job.state,
          work_status: status,
          landing_failure_reason: job.landing_failure_reason,
          pr_number: job.pr_number || job.external_pr_number,
          pr_is_external: App::Presentation.pr_external?(job),
          pr_path: App::Presentation.job_pr_url(job) || App::Presentation.external_pr_url(job),
          repository: repository_json(job.repository),
          latest_workflow_state: App::Presentation.workflow_dashboard_state(job.latest_workflow_state, job.latest_workflow_trigger_kind),
          latest_workflow_trigger_kind: job.latest_workflow_trigger_kind,
          latest_workflow_id: job.latest_workflow_id,
          started_at: job.started_at&.iso8601,
          created_at: job.created_at&.iso8601
        }
        if job.landing_queue_entry_key.to_s.start_with?("job_bundle:") && job.landing_queue_entry_key != entry_key
          json[:bundle_other_job_count] = (bundle_job_counts[job.landing_queue_entry_key] || 1) - 1
        elsif job.epic_id != landing_queue_entry_epic_id(entry_key)
          json[:epic_id] = job.epic_id
          json[:epic_title] = job.epic&.title
        end
        json
      end

      def landing_queue_entry_epic_id(entry_key)
        match = entry_key.to_s.match(/\Aepic:(\d+)\z/)
        match ? match[1].to_i : nil
      end
    end
  end
end
