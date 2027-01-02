module Actions
  # The same scopes drive the picker, the current-record check and the
  # operation under lock. Identifiers in the browser are only hints.
  module AdminTargets
    Target = Data.define(:type, :relation, :column, :label, :eligible, :version) do
      def revision(record)
        version.call(record)
      end

      def choice(record)
        { type:, id: record.id.to_s, revision: revision(record), label: label.call(record).truncate(250) }
      end

      def search(query, context)
        scope = relation.call
        text = query.strip
        if (match = /\A(?:([a-z]+)[- #]|#)?(\d+)\z/i.match(text))
          return [] if match[1] && ![ type, ("wf" if type == "workflow") ].include?(match[1].downcase)
          scope = scope.where(id: match[2])
        elsif text.present?
          return [] unless column
          scope = scope.where(scope.klass.arel_table[column].matches("%#{ActiveRecord::Base.sanitize_sql_like(text, "!")}%", "!"))
        end
        results = []
        scope.order(id: :desc).limit(context.limit).each do |record|
          break if context.cancelled?
          results << choice(record) if eligible.call(record)
        end
        results
      end
    end

    def self.target(type, relation, column, label, version: ->(row) { row.updated_at.iso8601(6) }, &eligible)
      Target.new(type, relation, column, label, eligible || ->(_) { true }, version)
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
    RETRY_STEP = ->(workflow) { RetryFailedStepEnqueuer.failed_step_for(workflow) }

    BY_COMMAND = {
      "download_archive" => target("archive", -> { RetentionArchive.joins(:archive_file_attachment).with_attached_archive_file }, :retention_key,
        ->(archive) { "#{archive.retention_key} · #{archive.archive_file.filename} · #{archive.pruned_before.to_date}" }),
      "kill_process" => target("process", -> { SpawnedProcess.running.where(kill_requested_at: nil) }, :kind,
        ->(process) { "##{process.id} · #{process.kind} · #{process.hostname} · PID #{process.pid}" }),
      "force_fail" => target("job", -> { Job.open_threads.includes(:dependencies) }, :issue_title, JOB_LABEL, version: method(:job_revision), &:may_force_fail?),
      "override_dependencies" => target("job", -> { Job.open_threads.where(id: JobDependency.select(:job_id), dependencies_overridden_at: nil) },
        :issue_title, JOB_LABEL, version: method(:job_revision)) do |job|
        job.open? && !job.dependencies_satisfied_for_execution? && (!job.epic || job.epic.releases_jobs_for_execution?)
      end,
      "retry_step" => target("workflow", -> { Workflow.where(state: "failed", cleaned_up_at: nil) }, nil,
        ->(workflow) { "#{WORKFLOW_LABEL.call(workflow)} · #{RETRY_STEP.call(workflow).kind}" },
        version: ->(workflow) { [ workflow.updated_at.iso8601(6), RETRY_STEP.call(workflow)&.cache_key_with_version ].join("/") }) do |workflow|
        workflow.retry_available? && RetryJobs::Modes::FailedStep.new(job: workflow.job, source_workflow_id: workflow.id).preflight.eligible?
      end,
      "cleanup_workspace" => target("workflow", -> { Workflow.terminal.where(cleaned_up_at: nil) }, nil, WORKFLOW_LABEL) do |workflow|
        !workflow.cleanup_blocked_by_active_descendants?
      end,
      "release_hold" => target("routing_hold", -> { ProviderRoutingHold.active }, :reason,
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
