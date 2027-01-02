module Actions
  # The same scopes drive the picker, the current-record check and the
  # operation under lock. Identifiers in the browser are only hints.
  module AdminTargets
    module Search
      def search(query, context)
        scope = relation.call
        text = query.strip
        if (match = /\A(?:([a-z]+)[- #]|#)?(\d+)\z/i.match(text))
          return [] if match[1] && ![ type, ("wf" if type == "workflow") ].include?(match[1].downcase)
          # An exact target can use its authoritative check directly, without
          # building the eligibility data for a whole page.
          return [] if context.cancelled?
          record = scope.find_by(id: match[2])
          return [ record && eligible_choice(record) ].compact
        elsif text.present?
          return [] unless column
          scope = scope.where(scope.klass.arel_table[column].matches("%#{ActiveRecord::Base.sanitize_sql_like(text, "!")}%", "!"))
        end
        results = []
        scope = scope.reorder(id: :desc)
        page = scope
        until out_of_time?(context)
          records = page.limit(context.limit).to_a
          break if records.empty?

          each_choice(records, context) do |row|
            results << row if row
            return results if results.length == context.limit
          end
          break if records.length < context.limit

          page = scope.where(scope.klass.arel_table[:id].lt(records.last.id))
        end
        results
      end

      # Leave time for Dispatch to revalidate the actor and provider before
      # its deadline, even when another batch of recoveries would be costly.
      def out_of_time?(context)
        context.cancelled? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= context.deadline - 0.05
      end
    end

    Target = Data.define(:type, :relation, :column, :label, :eligible, :version, :batch) do
      include Search

      def each_choice(records, context)
        (batch ? batch.call(records) : records).each do |record|
          break if out_of_time?(context)
          yield choice(record) if batch || eligible.call(record)
        end
      end

      def revision(record)
        version.call(record)
      end

      def choice(record)
        { type:, id: record.id.to_s, revision: revision(record), label: label.call(record).truncate(250) }
      end

      def eligible_choice(record)
        choice(record) if eligible.call(record)
      end
    end

    def self.target(type, relation, column, label, version: ->(row) { row.updated_at.iso8601(6) }, batch: nil, &eligible)
      Target.new(type, relation, column, label, eligible || ->(_) { true }, version, batch)
    end

    def self.user(**conditions)
      target("user", -> { User.where(conditions) }, :email_address, ->(user) { user.email_address })
    end

    def self.task(*states)
      target("maintenance_task", -> { MaintenanceTask.where(state: states) }, :title, ->(task) { "##{task.id} · #{task.title}" }) do |task|
        MaintenanceTasks::Registry.find(task.definition_key).present?
      end
    end

    def self.event(type, model)
      target(type, -> { model.all }, :message, ->(event) { "#{type} ##{event.id} · #{event.occurred_at.iso8601} · #{event.fingerprint}" })
    end

    # Dependency edits can leave the Job timestamp unchanged. Bind review to
    # the same edges that the operator saw, including their satisfaction modes.
    def self.job_revision(job)
      revisions = job.dependencies.map(&:cache_key_with_version).sort
      Digest::SHA256.hexdigest([ job.cache_key_with_version, *revisions ].join("/"))
    end

    JOB_LABEL = ->(job) { "#{job.slug} · #{job.title}" }
    WORKFLOW_LABEL = ->(workflow) { "#{workflow.slug} · #{workflow.job.slug}" }

    def self.override_candidates
      edges = [ :depends_on_job, :depends_on_epic ]
      Job.open_threads.where(id: JobDependency.select(:job_id), dependencies_overridden_at: nil)
        .preload(dependencies: edges, epic: { dependencies: edges })
    end

    # Match Workflow#live_descendants? without loading run payloads. A step
    # still marked running projects as terminal if it has a terminal run and
    # no active run. Cleanup itself checks the live state again.
    def self.cleanable(workflows)
      ids = workflows.map(&:id)
      steps = Step.where(workflow_id: ids).reorder(nil)
      runs = Run.where(step_id: steps.select(:id))
      blocked = SpawnedProcess.running.where(workflow_id: ids).pluck(:workflow_id).to_set
      active = runs.active.or(runs.where(id: AgentQuestion.active.reorder(nil).select(:run_id)))
        .or(runs.where(id: SpawnedProcess.running.select(:run_id)))
      blocked.merge(steps.where(id: active.select(:step_id)).distinct.pluck(:workflow_id))
      blocked.merge(steps.where(state: "running").where.not(id: runs.terminal.select(:step_id)).distinct.pluck(:workflow_id))
      workflows.reject { |workflow| blocked.include?(workflow.id) }
    end

    class RetryTarget
      include Search

      def type = "workflow"
      def column = nil
      def relation = method(:scope)

      def scope
        Workflow.where(state: "failed", cleaned_up_at: nil).joins(:job).preload(:job, :work_unit)
          .where(jobs: { state: RetryWorkflowEligibility::CANDIDATE_JOB_STATES })
      end

      def each_choice(records, context)
        jobs = records.map(&:job_id)
        latest = Workflow.where(job_id: jobs).group(:job_id).maximum(:id)
        busy = WorkUnits::Ownership.active_job_ids(jobs)
        candidates = records.select { |wf| latest[wf.job_id] == wf.id && !busy.include?(wf.job_id) }
        return if candidates.empty?
        Workflows::StepPreloader.attach!(candidates)
        exceptional = exceptional_ids(candidates)
        failed = candidates.reject { |wf| exceptional.include?(wf.id) }.flat_map(&:steps).select(&:failed?)
        ActiveRecord::Associations::Preloader.new(records: failed, associations: :step_detail_values).call
        candidates.each do |workflow|
          break if out_of_time?(context)
          steps = workflow.steps
          next unless steps.any? { |step| step.failed? || step.cancelled? || step.queued? }

          if !exceptional.include?(workflow.id) && (step = simple_failure(workflow))
            remediation = Remediation::Resolver.call(step:, workflow:)
            yield choice(workflow, step) if remediation.resume_step? || remediation.rebuild_unit?
          else
            yield eligible_choice(workflow)
          end
        end
      end

      # Exact rechecks and complex recoveries always use the owner preflight.
      # Reuse its resolved target for both the displayed kind and the revision.
      def eligible_choice(workflow)
        result = RetryJobs::Modes::FailedStep.new(job: workflow.job, source_workflow_id: workflow.id).preflight
        return unless result.eligible?

        step = workflow.steps.find { |candidate| candidate.id == result.details.fetch("failed_step_id") }
        choice(workflow, step) if step
      end

      private

      def choice(workflow, step)
        { type:, id: workflow.id.to_s, revision: [ workflow.updated_at.iso8601(6), step.cache_key_with_version ].join("/"),
          label: "#{WORKFLOW_LABEL.call(workflow)} · #{step.kind}" }
      end

      # Only an unclassified, unambiguous opening failure can be resolved
      # directly by the work definition. Other shapes may redirect to another
      # step, require guidance, or have an earlier workflow to consider.
      def simple_failure(workflow)
        return unless workflow.trigger_kind == "initial" && workflow.failure_reason.blank?
        return if workflow.job.pr_number || workflow.job.landing_failure_reason.present?
        return if workflow.steps.any? { |step| step.loop_id || step.queued? || step.cancelled? }

        failed = workflow.steps.select(&:failed?)
        return unless failed.one?
        step = failed.first
        return if step.retry_until_barrier_superseded? || step.details.to_h["failure_code"].present?

        step
      end

      def exceptional_ids(workflows)
        ids = workflows.map(&:id)
        special = WorkflowArtifactValue.where(workflow_id: ids, key: [ "failure_reason", GraderLoopProgress::STOP_ARTIFACT_KEY ]).pluck(:workflow_id).to_set
        special.merge(WorkflowWarning.where(workflow_id: ids, kind: Workflows::ImmutableReviewHeadBarrier::EXHAUSTION_WARNING_KIND).pluck(:workflow_id))
        special.merge(Run.joins(:step, :run_failure_classification).where(steps: { workflow_id: ids }).distinct.pluck("steps.workflow_id"))
        jobs = workflows.map(&:job_id)
        other = Run.active.where(job_id: jobs).distinct.pluck(:job_id).to_set
        other.merge(Workflow.where(job_id: jobs).where.not(id: ids).distinct.pluck(:job_id))
        workflows.each { |wf| special.add(wf.id) if other.include?(wf.job_id) }
        special
      end
    end

    BY_COMMAND = {
      "download_archive" => target("archive", -> { RetentionArchive.joins(:archive_file_attachment).with_attached_archive_file }, :retention_key,
        ->(archive) { "#{archive.retention_key} · #{archive.archive_file.filename} · #{archive.pruned_before.to_date}" }),
      "kill_process" => target("process", -> { SpawnedProcess.running.where(kill_requested_at: nil) }, :kind,
        ->(process) { "##{process.id} · #{process.kind} · #{process.hostname} · PID #{process.pid}" }),
      "force_fail" => target("job", -> { Job.open_threads.includes(:dependencies) }, :issue_title, JOB_LABEL, version: method(:job_revision), &:may_force_fail?),
      "override_dependencies" => target("job", method(:override_candidates),
        :issue_title, JOB_LABEL, version: method(:job_revision)) do |job|
        job.open? && !job.dependencies_satisfied_for_execution? && (!job.epic || job.epic.releases_jobs_for_execution?)
      end,
      "retry_step" => RetryTarget.new,
      "cleanup_workspace" => target("workflow", -> { Workflow.terminal.where(cleaned_up_at: nil).preload(:job) },
        nil, WORKFLOW_LABEL, batch: method(:cleanable)) { |workflow| !workflow.cleanup_blocked_by_active_descendants? },
      "release_hold" => target("routing_hold", -> { ProviderRoutingHold.active.preload(:workflow) }, :reason,
        ->(hold) { "##{hold.id} · #{hold.workflow.slug} · #{hold.reason}" }, version: ->(hold) { hold.lock_version.to_s }),
      "revoke_invitation" => target("invitation", -> { Invitation.pending }, :email_address, ->(invite) { invite.email_address }),
      "edit_user" => user,
      "pause_user" => user(scheduling_paused: false),
      "resume_user" => user(scheduling_paused: true),
      "start_task" => task("pending", "failed", "dismissed"),
      "pause_task" => task("running"),
      "resume_task" => task("paused"),
      "cancel_task" => task("running", "paused"),
      "dismiss_task" => task("pending", "failed")
    }.freeze

    EVENTS = [ event("browser_error", BrowserErrorEvent), event("backend_exception", BackendExceptionEvent) ].freeze
  end
end
