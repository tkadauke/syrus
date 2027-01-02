module Actions
  module Providers
    class Recovery
      KEY = "recovery"
      JOBS = %w[rebuild_merge_train eject_train_member emergency_land force_landing_recheck reconcile_job_state
        hold_job_relaunches retry_from_current_pr_branch repair_queue_affinity adopt_current_pr_head
        replace_pr_branch_with_workflow_output rerun_ci_repair cancel_stale_work base_refresh_retry_job
        reenqueue_work force_state_transition].freeze
      TYPES = JOBS.index_with("job").merge(
        "wake_landing_queue" => nil, "clear_provider_circuit" => "user", "wake_provider_admission" => "user",
        "reset_workspace" => "chat", "retire_terminal_work_unit" => "work_unit",
        "repair_provider_circuit_evidence" => "evidence"
      ).freeze
      AVAILABILITY = {
        "hold_job_relaunches" => :hold, "rebuild_merge_train" => :rebuild_train,
        "eject_train_member" => :eject_member, "rerun_ci_repair" => :repair_ci, "emergency_land" => :break_glass
      }.freeze

      # These preflights inspect live worker capacity, permissions or
      # operational locks. Require an exact ID instead of probing every
      # record on each keystroke.
      EXACT_LOOKUP = %w[repair_queue_affinity emergency_land hold_job_relaunches
        retire_terminal_work_unit reset_workspace].freeze

      JOB_LOOKUPS = {
        "reenqueue_work" => ->(rows, _) { rows.merge(RecoveryWork.jobs) },
        "rebuild_merge_train" => ->(rows, ctx) { train_choices(rows, ctx, eject: false) },
        "eject_train_member" => ->(rows, ctx) { train_choices(rows, ctx, eject: true) },
        "base_refresh_retry_job" => ->(rows, _) { rows.where(id: Workflow.where(state: %w[failed blocked]).select(:job_id)) },
        "cancel_stale_work" => ->(rows, _) {
          active = WorkUnit.where(state: WorkUnits::Ownership::ACTIVE_STATES, kind: WorkDefinitions.first_class_work_unit_kinds)
          rows.where(id: Run.active.select(:job_id)).or(rows.where(id: WorkUnitMember.where(work_unit: active).select(:job_id)))
        },
        "force_landing_recheck" => ->(rows, _) { tracked_prs(rows) },
        "rerun_ci_repair" => ->(rows, _) {
          locked = WorkUnitLock.active.where("lock_key LIKE ?", "job:%").select("SUBSTR(lock_key, 5)")
          tracked_prs(rows).where.not(state: "closed").where.not(id: locked)
        },
        "adopt_current_pr_head" => ->(rows, _) { diverged(rows) },
        "retry_from_current_pr_branch" => ->(rows, _) { diverged(rows).where.not(state: "closed") },
        "replace_pr_branch_with_workflow_output" => ->(rows, _) { diverged(rows).where.not(state: %w[closed approved landing]) }
      }.freeze

      class << self
        def discover(context)
          return {} unless allowed?(context.user)

          current = context.current
          if current && current[:type].in?(%w[job chat]) && !current[:id].match?(/\A[1-9]\d{0,17}\z/)
            return {}
          end
          job = Job.find_by(id: current[:id]) if current && current[:type] == "job"
          TYPES.each_with_object({}) do |(key, type), rows|
            break if context.cancelled?
            next unless enabled?(key)
            if type == "chat" && current && current[:type] == type
              chat = coding_chats(context.user).find_by(id: current[:id])
              next unless chat&.coding_checkout_branch.present?
              ready = revision(chat) == current[:revision] && !chat.turn_in_flight? && !chat.shell_command_in_flight?
              rows[key] = ready || I18n.t("recovery_actions.stale")
            elsif type == "job" && current && current[:type] == type
              next unless job && visible?(key, job, context.user)
              rows[key] = current[:revision] == revision(job) ? availability(key, job) : I18n.t("recovery_actions.stale")
            else
              rows[key] = true
            end
          end
        end

        def allowed?(user) = user.admin? && !Current.delegated_repository_ids

        def enabled?(key)
          return Feature.coding_mode_enabled? if key == "reset_workspace"
          return Feature.emergency_land_enabled? && Feature.coding_mode_enabled? if key == "emergency_land"

          TYPES.key?(key)
        end

        def visible?(key, job, user)
          return job.user_id == user.id if key == "base_refresh_retry_job"
          if key == "emergency_land"
            return user.repositories.active.exists?(id: job.repository_id) &&
              EmergencyLand::Permission.granted?(user:, repository: job.repository)
          end
          return JobPolicy.new(user, job).manage_execution? if key == "hold_job_relaunches"
          if %w[rebuild_merge_train eject_train_member].include?(key)
            train = Repairs::Train.latest(job)
            return train && Repairs::Train.new(train).authorized?(user)
          end
          true
        end

        def availability(key, job)
          return false if %w[force_landing_recheck rerun_ci_repair].include?(key) && !job.has_pull_request?
          return false if %w[rerun_ci_repair retry_from_current_pr_branch].include?(key) && !job.open?
          return false if key == "emergency_land" && (job.branch_name.blank? || !EmergencyLand::Lander.eligible_state?(job))
          return false if key == "base_refresh_retry_job" && !job.workflows.where(state: %w[failed blocked]).exists?
          if key == "repair_queue_affinity"
            return false unless RecoveryWork.queued_runs.exists?(job_id: job.id)
            return RecoveryWork.dead_queues(job).any? || I18n.t("recovery_actions.no_dead_queue")
          end
          return RecoveryWork.jobs.exists?(id: job.id) if key == "reenqueue_work"
          return false if key == "cancel_stale_work" && !job.runs.active.exists? && job.active_runtime_workflows.empty?
          if %w[adopt_current_pr_head replace_pr_branch_with_workflow_output retry_from_current_pr_branch].include?(key)
            unresolved = job.workflows.joins(:workflow_artifact_values)
              .where(workflow_artifact_values: { key: "branch_divergence" })
              .where.not(id: WorkflowArtifactValue.where(key: "branch_divergence_recovery").select(:workflow_id))
            return false unless job.has_pull_request? && unresolved.exists?
            if key == "replace_pr_branch_with_workflow_output" && (job.closed? || job.approved? || job.landing?)
              return I18n.t("recovery_actions.unapprove")
            end
          end
          operation = AVAILABILITY[key]
          return true unless operation

          entry = Repairs::Availability.new(job).public_send(operation)
          entry.available? || (entry.disabled? && entry.message)
        end

        def coding_chats(user)
          ChatSession.active.visible.ordinary_chats.coding.where(user:, conversation_kind: "direct")
        end

        def target_types(key)
          return %w[evidence classification] if key == "repair_provider_circuit_evidence"

          Array(TYPES.fetch(key))
        end

        def scope(key, user, type)
          return user.jobs if key == "base_refresh_retry_job"

          {
            "job" => -> { Job.all }, "user" => -> { User.all }, "chat" => -> { coding_chats(user) },
            "work_unit" => -> { WorkUnit.all }, "classification" => -> { RunFailureClassification.unrepaired_for_circuit },
            "evidence" => -> { ProviderAvailabilityEvidence.negative.unrepaired_for_circuit }
          }.fetch(type).call
        end

        def revision(record)
          return AdminTargets.user.revision(record) if record.is_a?(User)
          return record.entity_revision.to_s if record.respond_to?(:entity_revision)

          record.cache_key_with_version.split("/").last
        end

        def structured_quota?(record)
          record.source == "usage_probe" && record.status.in?(%w[exhausted warning]) && record.details.to_h["snapshot"].present?
        end

        def lookup(key, query, context)
          return [] unless allowed?(context.user) && enabled?(key)

          target_types(key).flat_map { |type| choices(key, type, query, context) }.first(context.limit)
        end

        private

        def tracked_prs(rows)
          rows.where.not(pr_number: nil).or(rows.where.not(external_pr_number: nil))
        end

        def diverged(rows)
          sources = Workflow.where(id: WorkflowArtifactValue.where(key: "branch_divergence").select(:workflow_id))
            .where.not(id: WorkflowArtifactValue.where(key: "branch_divergence_recovery").select(:workflow_id))
          tracked_prs(rows).where(id: sources.select(:job_id))
        end

        # A train has one shared preflight, even when it contains many Jobs.
        def train_choices(records, context, eject:)
          ids = MergeTrainMember.where(job_id: records.select(:id)).group(:job_id).select("MAX(merge_train_id)")
          eligible = []
          trains = MergeTrain.where(id: ids, state: "failed").preload(:repository, :epic, members: { job: [ :repository, :user ] })
          trains.find_each(order: :desc, batch_size: 8) do |train|
            break if context.cancelled? || eligible.size >= [ context.limit, 8 ].min

            repair = Repairs::Train.new(train, preloaded: true)
            next unless repair.authorized?(context.user)

            if eject
              conflict = repair.conflict_id
              next unless conflict && Repairs::Train.new(train, eject: conflict, preloaded: true).blocker.nil?

              eligible << conflict
            elsif repair.blocker.nil?
              eligible.concat(repair.heads.keys)
            end
          end
          records.where(id: eligible)
        end

        def choices(key, type, query, context)
          return [] if context.cancelled?

          id = query.strip.sub(/\A#{type}-/i, "")
          return [] unless id.empty? || id.match?(/\A[1-9]\d{0,17}\z/)

          records = scope(key, context.user, type)
          return [] if id.empty? && EXACT_LOOKUP.include?(key)
          records = records.where(id:) if id.present?
          records = JOB_LOOKUPS.fetch(key).call(records, context) if id.empty? && JOB_LOOKUPS.key?(key)
          records.reorder(id: :desc).limit(id.present? ? 1 : [ context.limit, 8 ].min).filter_map do |record|
            break [] if context.cancelled?
            next if type == "job" && id.present? && !(visible?(key, record, context.user) && availability(key, record) == true)
            next if type == "evidence" && structured_quota?(record)
            next if type == "work_unit" && !RepairPreflight.terminal_work_unit(work_unit: record).eligible?
            next if type == "chat" && (record.coding_checkout_branch.blank? || record.turn_in_flight? || record.shell_command_in_flight?)

            detail = { "user" => :display_name, "job" => :state, "chat" => :coding_checkout_branch,
              "work_unit" => :state, "evidence" => :provider, "classification" => :classification }.fetch(type)
            { type:, id: record.id.to_s, revision: revision(record),
              label: "#{type.upcase}-#{record.id} · #{record.public_send(detail)}".truncate(256) }
          end
        end
      end
    end
  end
end
