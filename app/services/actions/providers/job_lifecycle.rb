module Actions
  module Providers
    class JobLifecycle
      KEY = "job_lifecycle"
      REVIEW = %w[approve unapprove].freeze
      MANAGEMENT = %w[start release_from_backlog move_to_backlog accept_triage reject_triage
        override_planned_execution run_again retry_implementation restart reset cancel file_question_fix
        dismiss_workflow stop_landing close_investigation reopen repair pause unpause open_in_local_mode
        cancel_local_mode open_in_coding_mode close].freeze

      # Narrow the candidate set before applying the individual policy and
      # preflight checks. Otherwise recent closed Jobs can fill the whole picker.
      STATES = {
        "start" => %w[queued], "release_from_backlog" => %w[backlog],
        "move_to_backlog" => %w[needs_triage blocked_by_epic queued],
        "accept_triage" => %w[triaging], "reject_triage" => %w[triaging],
        "override_planned_execution" => PlannedExecutionOverrides::Operation::PLACEMENT_STATES,
        "restart" => %w[failed closed], "reset" => %w[failed], "stop_landing" => %w[landing],
        "approve" => %w[implemented], "unapprove" => %w[approved],
        "close_investigation" => %w[implemented], "reopen" => %w[closed],
        "open_in_local_mode" => %w[implemented approved], "cancel_local_mode" => %w[coding],
        "open_in_coding_mode" => %w[implemented approved coding]
      }.freeze

      def self.discover(context)
        user = context.user
        commands = {}
        if Repository.accessible_to(user).merge(Repository.writable_by(user)).active.exists?
          commands["new_job"] = true
          commands["use_prompt_template"] = true if PromptTemplate.all.any?
        end
        target = context.current
        if target&.fetch(:type) == "job"
          job = Job.visible_to(user).find_by(id: target[:id])
          return commands unless job && job.id.to_s == target[:id] && job.entity_revision.to_s == target[:revision]

          owner = new(job, user)
          (MANAGEMENT + REVIEW).each do |key|
            break if context.cancelled?

            commands[key] = owner.status(key)
          end
        else
          scope = managed(user)
          states = scope.distinct.pluck(:state)
          keys = MANAGEMENT.select { |key| states.intersect?(STATES.fetch(key, states)) }
          keys -= %w[cancel close pause unpause run_again retry_implementation file_question_fix] if (states - %w[closed]).empty?
          keys.delete("unpause") unless scope.where(manual_paused: true).exists?
          keys.delete("start") unless scope.where(kind: "direct", user_id: user.id, state: "queued").exists?
          review_states = JobPolicy.reviewable_by(user).where(state: STATES.values_at(*REVIEW).flatten).distinct.pluck(:state)
          keys.concat(REVIEW.select { |key| review_states.intersect?(STATES.fetch(key)) })
          keys -= %w[open_in_local_mode cancel_local_mode] unless Feature.local_mode_enabled?
          keys.delete("open_in_coding_mode") unless Feature.coding_mode_enabled?
          keys.each { |key| commands[key] = true }
        end
        commands
      end

      def self.managed(user)
        scope = Job.visible_to(user)
        return scope if user.admin?

        scope.effectively_owned_by(user)
      end

      def self.lookup(key, query, context)
        return [] if context.current&.fetch(:type) == "job" || !(MANAGEMENT + REVIEW).include?(key)

        scope = REVIEW.include?(key) ? JobPolicy.reviewable_by(context.user) : managed(context.user)
        scope = scope.where(state: STATES[key]) if STATES.key?(key)
        scope = scope.where.not(state: "closed") if %w[cancel close pause unpause].include?(key)
        scope = scope.where(manual_paused: key == "unpause") if %w[pause unpause].include?(key)
        scope = scope.where(investigation: true) if key == "close_investigation"
        scope = scope.where(user_id: context.user.id, kind: "direct") if key == "start"
        scope = scope.where.not(id: Run.where.not(job_id: nil).select(:job_id)) if key == "start"
        if key == "move_to_backlog"
          scope = scope.where.not(id: Workflow.where(state: %w[queued running]).select(:job_id))
        end
        if %w[run_again retry_implementation].include?(key)
          openings = Workflow.where(trigger_kind: RetryWorkflowEligibility::OPENING_TRIGGER_KINDS)
          scope = scope.where.not(state: %w[closed backlog approved landing]).where(id: openings.select(:job_id))
        end
        if key == "dismiss_workflow"
          scope = scope.where(id: dismissible_workflows.select(:job_id))
        end
        scope = scope.where.not(state: "closed") if key == "repair" && !context.user.admin?
        term = query.strip
        if /\A(?:JOB-|#)?\d+\z/i.match?(term)
          scope = scope.where(id: term[/\d+/])
        elsif term.present?
          scope = scope.where("jobs.issue_title LIKE :term OR jobs.slug LIKE :term", term: "%#{Job.sanitize_sql_like(term)}%")
        end
        choices = []
        jobs = scope.includes(:repository).reorder(updated_at: :desc, id: :desc).limit(context.limit).to_a
        eligible = Lookup.new(jobs, context.user).predicate(key)
        jobs.each do |job|
          break if context.cancelled?

          next unless eligible.call(job)

          choices << { type: "job", id: job.id.to_s, revision: job.entity_revision.to_s,
            label: [ job.slug, job.repository.slug, job.issue_title ].compact.join(" · ").truncate(256) }
        end
        choices
      end

      def initialize(job, user)
        @job, @user = job, user
        @policy = JobPolicy.new(user, job)
      end

      def status(key)
        return unless REVIEW.include?(key) || MANAGEMENT.include?(key)
        return unless REVIEW.include?(key) ? review? : manage?

        public_send(key)
      end

      def start
        return unless job.user_id == user.id && job.direct? && job.queued? && !job.runs.exists?

        idle
      end

      def release_from_backlog = job.backlog? && job.may_release_from_backlog? && idle
      def move_to_backlog = job.open? && !job.triaging? && job.may_move_to_backlog? && idle
      def accept_triage = job.awaiting_triage_decision?
      alias reject_triage accept_triage

      def override_planned_execution
        return unless PlannedExecutionOverrides::Operation::PLACEMENT_STATES.include?(job.state)

        PlannedExecutionOverrides::Operation.new(job:, profile: "linux", actor: user,
          reason: "eligibility check", provenance: "job_ui").inspect(lightweight: true).eligible
      end

      def run_again
        return if job.closed? || job.backlog? || job.approved? || job.landing?
        return idle unless idle == true

        RetryJobs::Modes::Auto.new(job:).preflight.eligible?
      end

      def retry_implementation
        return if job.closed? || job.backlog? || job.approved? || job.landing?

        RetryJobs::Modes::Implementation.new(job:).preflight.eligible?
      end

      # Restart preflight reconciles terminal ownership. Discovery must be read-only.
      def restart
        return false if job.cron? || idle != true
        return job.infrastructure? if job.closed?

        job.failed? && job.landing_failure_reason.blank? && !availability.retry_step.available? && !availability.new_attempt.available?
      end

      def reset
        return unless job.failed?

        ResetJobs::Operation.preflight(job) || true
      end

      def cancel = job.open?
      def close = job.may_close?

      def file_question_fix
        workflow = job.latest_workflow
        workflow&.running? && workflow.active_agent_questions?
      end

      def dismiss_workflow = workflows.exists?
      def stop_landing = job.landing?

      def approve
        return unless job.implemented? && !job.investigation? && job.can_add_job_approval?(user)

        entry = availability.approve
        entry.available? || entry.message
      end

      def unapprove = job.may_unapprove?
      def close_investigation = job.investigation? && job.implemented?
      def reopen = job.closed? && availability.reopen.available?
      def repair = repairs.any?
      def pause = job.open? && !job.manual_paused?
      def unpause = job.open? && job.manual_paused?

      def open_in_local_mode
        return unless Feature.local_mode_enabled? && (job.implemented? || job.approved?) && !job.linked_chat_id

        local_chats.exists? || I18n.t("api.job_lifecycle.local_mode_chat_missing")
      end

      def cancel_local_mode
        Feature.local_mode_enabled? && job.coding? && local_chats.exists?(id: job.linked_chat_id)
      end

      def open_in_coding_mode
        return unless Feature.coding_mode_enabled? && (job.implemented? || job.approved? || job.coding?)

        payload = App::JobDetailPayload.new(job:, user:)
        payload.coding_mode_takeover_available? || I18n.t("api.job_actions.coding_blocked")
      end

      PICKERS = {
        "close" => [ :closure_reason, :closure_options ],
        "file_question_fix" => [ :question_ids, :question_options ],
        "open_in_local_mode" => [ :chat_id, :chat_options ],
        "dismiss_workflow" => [ :workflow_id, :workflow_options ],
        "repair" => [ :operation, :repair_options ]
      }.freeze

      def options(key)
        picker = PICKERS[key]
        picker ? public_send(picker.last) : []
      end

      def valid_selection?(key, params)
        picker = PICKERS[key]
        return true unless picker

        options(key).any? do |choice|
          choice[:value] == params[picker.first].to_s &&
            (!choice[:workflow_id] || choice[:workflow_id].to_s == params[:workflow_id].to_s) &&
            (!choice[:unit] || choice[:unit].to_s == params[:work_unit_id].to_s)
        end
      end

      def closure_options
        %w[obsolete out_of_scope wont_do infeasible].map do |reason|
          { value: reason, requires_note: Job::ClosureReason.fetch(reason).requires_note }
        end
      end

      def question_options
        workflow = job.latest_workflow
        return [] unless workflow&.running?

        questions = AgentQuestion.active.where(run_id: workflow.runs.select(:id)).reorder(:id).to_a
        return [] if questions.empty?

        [ { workflow_id: workflow.id, value: questions.map(&:id).join(","), label: questions.flat_map(&:questions_payload).pluck(:question).join(" · ") } ]
      end

      def chat_options
        local_chats.order(updated_at: :desc, id: :desc).limit(Catalog::MAX).pluck(:id, :title).map do |id, title|
          { value: id.to_s, label: "##{id} · #{title}" }
        end
      end

      def workflow_options
        workflows.order(id: :desc).limit(Catalog::MAX).map { |workflow| { value: workflow.id.to_s, label: workflow.slug } }
      end

      def repair_options
        repairs.map { |operation| { value: operation, unit: operation == "release_lock" ? availability.releasable_unit.id : nil } }
      end

      private

      attr_reader :user, :job

      def manage?
        return @manage if defined?(@manage)

        @manage = @policy.manage_execution?
      end

      def review?
        return @review if defined?(@review)

        @review = @policy.review?
      end

      def idle
        @idle ||= if job.runs.active.exists? || WorkUnits::Ownership.active_for_job?(job)
          I18n.t("api.job_lifecycle.run_active")
        else
          true
        end
      end

      def self.dismissible_workflows
        Workflow.where(state: Workflow::OPERATOR_DISMISSABLE_STATES, trigger_kind: Workflow::TriggerKind::IMPLEMENTED_STATE_COMPATIBLE_VALUES)
      end

      def workflows = self.class.dismissible_workflows.where(job_id: job.id)

      def local_chats = user.accessible_chat_sessions.active.where(mode: "local")
      def availability = @availability ||= Repairs::Availability.new(job, can_release_lock: @policy.administer?)

      def repairs
        @repairs ||= Repairs::JobOperation::OPERATIONS.select { |operation| availability.public_send(operation).available? }
      end
    end
  end
end
