module Actions
  module Providers
    class DashboardJobs
      KEY = "dashboard_jobs"
      WRITES = %w[retry retry_provider close accept_triage release_from_backlog move_to_backlog set_priority pause unpause apply_tag].freeze
      REVIEWS = %w[approve review_approve commit_review_approval].freeze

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
        capabilities = payload.selection_capabilities(@jobs)
        if capabilities.any? { |row| row[:retry] }
          opened = Workflow.where(job_id: @jobs.map(&:id), trigger_kind: RetryWorkflowEligibility::OPENING_TRIGGER_KINDS).distinct.pluck(:job_id)
          @jobs.zip(capabilities).each { |job, row| row[:retry] = false unless opened.include?(job.id) }
        end
        allowed = %w[copy_identifiers export_selection]
        policies = @jobs.map { |job| JobPolicy.new(@user, job) }
        permitted = []
        if policies.all?(&:write?)
          permitted.concat(WRITES)
          allowed << "apply_tag"
          allowed << "retry_provider" if @user.configured_agent_providers.any? && capabilities.all? { |row| row[:retry] }
          if @jobs.all? { |job| RepositoryPolicy.new(@user, job.repository).write? }
            permitted << "add_to_epic"
            allowed << "add_to_epic" if attachable?
          end
        end
        if policies.all?(&:review?)
          permitted.concat(REVIEWS)
          allowed.concat(REVIEWS) if capabilities.all? { |row| row[:approve] } && @jobs.all?(&:implemented?)
        end
        permitted << "claim" if policies.all?(&:claim?)
        permitted << "release_claim" if policies.all?(&:unclaim?)
        permitted << "assign_owner" if policies.all?(&:administer?)
        allowed.concat(permitted.select { |key| capabilities.all? { |row| row[key.to_sym] } })
        allowed.delete("move_to_backlog") if allowed.include?("move_to_backlog") && !@jobs.all?(&:may_move_to_backlog?)
        (allowed | permitted).index_with { |key| allowed.include?(key) ? true : I18n.t("api.dashboard.selection_blocked") }
      end

      def owners
        # Use the same candidate set as the dashboard owner control, restricted
        # to people able to access every selected repository.
        repos = @jobs.map(&:repository).uniq
        App::DashboardPayload.new(user: @user, params: { subject: "job" }).owner_options.select do |owner|
          repos.all? { |repo| repo.member_at_least?(owner, "read") }
        end
      end

      def epics
        Epic.accessible_to(@user).non_terminal.where(repository_id: @jobs.first.repository_id, user_id: @jobs.first.user_id)
      end

      private

      def attachable?
        @jobs.map { |job| [ job.user_id, job.repository_id, job.effective_owner_id ] }.uniq.one? &&
          @jobs.all? { |job| !job.epic_id && !job.investigation? && !job.main_grader? && job.backlog? && job.definition_editable? } &&
          epics.exists?
      end
    end
  end
end
