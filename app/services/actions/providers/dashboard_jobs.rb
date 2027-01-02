module Actions
  module Providers
    class DashboardJobs
      KEY = "dashboard_jobs"
      WRITES = %w[retry retry_provider close accept_triage release_from_backlog move_to_backlog set_priority pause unpause apply_tag].freeze
      REVIEWS = %w[approve review_approve commit_review_approval].freeze

      # Only the visibility and repository grant lookups differ from JobPolicy.
      class SelectionPolicy < JobPolicy
        def initialize(user, job, visible_ids, writable_ids)
          super(user, job)
          @visible_ids, @writable_ids = visible_ids, writable_ids
        end

        private

        def visible? = @visible_ids.include?(record.id)
        def repository_writer? = @writable_ids.include?(record.repository_id)
      end

      def self.revision(job)
        job.updated_at.utc.iso8601(6)
      end

      def self.discover(context)
        return {} unless context.current&.dig(:type) == "dashboard" && context.current[:id] == "job"
        return {} unless context.selection.size >= 2 && context.selection.all? { |target| target[:type] == "job" }

        jobs = Job.visible_to(context.user).joins(:repository).where(repositories: { archived_at: nil })
          .where(id: context.selection.pluck(:id)).includes(:repository).index_by { |job| job.id.to_s }
        return {} unless context.selection.all? { |target| jobs[target[:id]] && revision(jobs[target[:id]]) == target[:revision] }

        new(context.user, jobs.values).availability
      end

      def self.lookup(*) = []

      def initialize(user, jobs)
        @user, @jobs = user, jobs
      end

      def availability
        payload = App::DashboardPayload.new(user: @user, params: { subject: "job" })
        ids = @jobs.map(&:id)
        visible = Job.visible_to(@user).where(id: ids).pluck(:id).to_set
        return {} unless visible.size == ids.size

        writable = Repository.writable_by(@user).where(id: @jobs.map(&:repository_id)).pluck(:id).to_set
        policies = @jobs.map { |job| SelectionPolicy.new(@user, job, visible, writable) }
        capabilities = payload.selection_capabilities(@jobs, policies)
        if capabilities.any? { |row| row[:retry] }
          opened = Workflow.where(job_id: @jobs.map(&:id), trigger_kind: RetryWorkflowEligibility::OPENING_TRIGGER_KINDS).distinct.pluck(:job_id)
          @jobs.zip(capabilities).each { |job, row| row[:retry] = false unless opened.include?(job.id) }
        end
        allowed = %w[copy_identifiers export_selection]
        permitted = []
        if policies.all?(&:write?)
          permitted.concat(WRITES)
          allowed << "apply_tag"
          allowed << "retry_provider" if @user.configured_agent_providers.any? && capabilities.all? { |row| row[:retry] }
          if @jobs.all? { |job| writable.include?(job.repository_id) }
            permitted << "add_to_epic"
            allowed << "add_to_epic" if attachable?
          end
        end
        if policies.all?(&:review?)
          permitted.concat(REVIEWS)
          if @jobs.all? { |job| Jobs::Approvable.approvable_by?(job, @user) } &&
              !Job.where(id: ids).where(id: Jobs::Approvable.current_approval_job_ids(@user)).exists?
            allowed << "approve"
            allowed.concat(%w[review_approve commit_review_approval]) if review_run_ids.size == ids.size
          end
        end
        permitted << "claim" if policies.all?(&:claim?)
        permitted << "release_claim" if policies.all?(&:unclaim?)
        permitted << "assign_owner" if policies.all?(&:administer?)
        allowed.concat((permitted - REVIEWS).select { |key| capabilities.all? { |row| row[key.to_sym] } })
        allowed.delete("move_to_backlog") if allowed.include?("move_to_backlog") && !@jobs.all?(&:may_move_to_backlog?)
        (allowed | permitted).index_with { |key| allowed.include?(key) ? true : I18n.t("api.dashboard.selection_blocked") }
      end

      def owners
        # Use the same candidate set as the dashboard owner control, restricted
        # to people able to access every selected repository.
        repos = @jobs.map(&:repository_id).uniq
        grants = RepositoryMembership.where(repository_id: repos).pluck(:user_id, :repository_id)
        grants.concat(TeamMembership.joins(team: :team_repositories)
          .where(team_repositories: { repository_id: repos }).pluck(:user_id, "team_repositories.repository_id"))
        memberships = grants.group_by(&:first).transform_values { |rows| rows.map(&:last).uniq }
        App::DashboardPayload.new(user: @user, params: { subject: "job" }).owner_options.select do |owner|
          owner.admin? || memberships.fetch(owner.id, []).size == repos.size
        end
      end

      def epics
        conflicts = Job.where.not(epic_id: nil).where.not(state: "closed")
          .where("COALESCE(jobs.owner_user_id, jobs.user_id) <> ?", @jobs.first.effective_owner_id)
        Epic.accessible_to(@user).non_terminal.where(repository_id: @jobs.first.repository_id, user_id: @jobs.first.user_id)
          .where.not(id: conflicts.select(:epic_id))
      end

      def review_runs
        Run.where(id: review_run_ids.values).preload(:run_diff).index_by(&:job_id)
      end

      private

      # Match ImmutableReviewHeadBarrier's last Run per successful mutation.
      # Discovery reads only identities. Fetch the patches when opening the screen.
      def review_run_ids
        @review_run_ids ||= begin
          workflows = Job.latest_workflow_refs_for(@jobs.map(&:id)).values.map(&:first).compact
          rows = Run.joins(:step).where(steps: { workflow_id: workflows, state: "succeeded",
            kind: Workflows::ImmutableReviewHeadBarrier::MUTATION_KINDS })
            .reorder("steps.position DESC, steps.id DESC, runs.created_at DESC, runs.id DESC")
            .pluck("runs.job_id", "steps.id", "runs.id", "runs.head_sha", Arel.sql(RunDiff.byte_length_sql(:agent_diff)))
          rows.uniq { |_, step_id, *| step_id }
            .select { |_, _, _, head, _| head.present? }
            .uniq(&:first)
            .filter_map { |job_id, _, run_id, _, length| [ job_id, run_id ] if length.to_i.positive? }.to_h
        end
      end

      # Batch the execution-evidence checks from Job#definition_immutability_reason.
      # The write also checks the canonical predicate under the lineage locks.
      def execution_started?
        ids = @jobs.map(&:id)
        [ Workflow, Run ].any? { |model| model.where(job_id: ids).where("started_at IS NOT NULL OR state IN (?)", %w[running succeeded]).exists? } ||
          WorkUnit.left_joins(:workflow, :work_unit_members)
            .where("workflows.job_id IN (:ids) OR work_unit_members.job_id IN (:ids) OR (work_units.scope_type = 'job' AND work_units.scope_id IN (:ids))", ids:)
            .where("work_units.started_at IS NOT NULL OR work_units.state IN (?)", %w[running succeeded]).exists?
      end

      def attachable?
        @jobs.map { |job| [ job.user_id, job.repository_id, job.effective_owner_id ] }.uniq.one? &&
          @jobs.all? { |job| !job.epic_id && !job.investigation? && !job.main_grader? && job.backlog? } &&
          epics.exists? && !execution_started?
      end
    end
  end
end
