require "mcp"

module Mcp::Tools
  class AddJobDependencyTool < MCP::Tool
    tool_name "add_job_dependency"

    description "Add a Job dependency so that one Job waits for another Job or Epic. " \
                "Supply exactly one of depends_on_job_id (a prerequisite Job) or " \
                "depends_on_epic_id (a prerequisite Epic). By default the target must " \
                "finish successfully; use satisfaction_mode='closed' only for cleanup " \
                "or teardown gates where any terminal close is acceptable. Use " \
                "satisfaction_mode='landed' to require durable evidence that a prerequisite Job landed. Use " \
                "satisfaction_mode='deployment_stage' with required_deployment_stage_name " \
                "to wait for a configured deployment stage on a prerequisite Job."

    input_schema(
      properties: {
        job_id: { type: "integer", description: "Syrus Job id to update." },
        depends_on_job_id: { type: "integer", description: "Syrus Job id that must satisfy the dependency first." },
        depends_on_epic_id: { type: "integer", description: "Syrus Epic id that must satisfy the dependency first." },
        satisfaction_mode: {
          type: "string",
          enum: JobDependency::SATISFACTION_MODES,
          description: "success may release execution from an implemented PR; landed requires a successfully closed Job with durable landing evidence (or a genuine no_changes close); closed waits for any terminal close; deployment_stage waits for a configured deployment stage. Defaults to success."
        },
        required_deployment_stage_name: { type: "string", description: "Deployment stage name required when satisfaction_mode is deployment_stage." },
        hold_running: { type: "boolean", description: "When the edit leaves the Job's active Run executing ahead of its dependencies, request a confirmed hold_job instead of rejecting the edit: on confirmation the edit is applied and the Job's active work is cancelled, returning it to waiting. Requires owning the Job (or an admin). Defaults to false: the edit is rejected, naming the active Run." },
        reason: { type: "string", description: "Audit reason for the hold requested with hold_running." }
      },
      required: %w[job_id]
    )

    class << self
      include DependencyEditHoldSupport

      def call(job_id:, depends_on_job_id: nil, depends_on_epic_id: nil, satisfaction_mode: "success", required_deployment_stage_name: nil, hold_running: false, reason: nil, server_context:)
        chat_session = server_context.fetch(:chat_session)
        user = chat_session.user
        satisfaction_mode = satisfaction_mode.presence || "success"
        return Mcp::Tools.invalid("satisfaction_mode must be one of: #{JobDependency::SATISFACTION_MODES.join(', ')}") unless
          JobDependency::SATISFACTION_MODES.include?(satisfaction_mode)

        return Mcp::Tools.invalid("exactly one of depends_on_job_id or depends_on_epic_id must be supplied") if
          depends_on_job_id.nil? == depends_on_epic_id.nil?

        job = job_scope_for(user).find_by(id: job_id)
        return Mcp::Tools.invalid("job not found: #{job_id}") unless job

        begin
          if depends_on_job_id
            guarded_edit(job) { add_job_target(job, depends_on_job_id, user, satisfaction_mode, required_deployment_stage_name) }
          else
            guarded_edit(job) { add_epic_target(job, depends_on_epic_id, user, satisfaction_mode, required_deployment_stage_name) }
          end
        rescue JobDependencyEditGuard::ActiveRunRejection => e
          raise unless hold_running == true

          request_hold_for_dependency_edit(server_context:, job:, tool_name: tool_name, reason:, arguments: {
            job_id: job.id, depends_on_job_id:, depends_on_epic_id:, satisfaction_mode:, required_deployment_stage_name:
          })
        end
      rescue JobDependencyEditGuard::ActiveRunRejection => e
        Mcp::Tools.invalid(e.message)
      rescue ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
      end

      private

      # Runs the edit and the post-edit start-gate check in one transaction so a
      # rejection (an active Run under unsatisfied dependencies) rolls the edit back.
      def guarded_edit(job)
        ApplicationRecord.transaction do
          response = yield
          JobDependencyEditGuard.enforce!(job)
          response
        end
      end

      def add_job_target(job, depends_on_job_id, user, satisfaction_mode, required_deployment_stage_name)
        depends_on_job = job_scope_for(user).find_by(id: depends_on_job_id)
        return Mcp::Tools.invalid("job not found: #{depends_on_job_id}") unless depends_on_job

        dependency = JobDependency.find_or_initialize_by(
          job: job,
          depends_on_job: depends_on_job
        )
        dependency.source = "manual"
        dependency.created_by_user ||= user
        dependency.satisfaction_mode = satisfaction_mode
        dependency.required_deployment_stage_name = required_deployment_stage_name
        dependency.save!

        success_payload(job.reload, user)
      end

      def add_epic_target(job, depends_on_epic_id, user, satisfaction_mode, required_deployment_stage_name)
        epic = epic_scope_for(user).find_by(id: depends_on_epic_id)
        return Mcp::Tools.invalid("epic not found: #{depends_on_epic_id}") unless epic

        dependency = JobDependency.find_or_initialize_by(
          job: job,
          depends_on_epic: epic
        )
        dependency.source = "manual"
        dependency.created_by_user ||= user
        dependency.satisfaction_mode = satisfaction_mode
        dependency.required_deployment_stage_name = required_deployment_stage_name
        dependency.save!

        success_payload(job.reload, user)
      end

      def success_payload(job, user)
        rows = job.dependencies.order(:id).map { |dependency| dependency_payload(dependency) }
        job_ids = rows.filter_map { |row| row[:depends_on_job_id] }.sort
        epic_ids = rows.filter_map { |row| row[:depends_on_epic_id] }.sort
        jobs = job_scope_for(user).where(id: job_ids).with_latest_workflow_snapshot.index_by(&:id)
        epics = epic_scope_for(user).where(id: epic_ids).pluck(:id, :state).to_h
        rows.each do |row|
          if (target = jobs[row[:depends_on_job_id]])
            row.merge!(state: target.state, work_status: App::WorkStatus.job(target))
          elsif (state = epics[row[:depends_on_epic_id]])
            row[:state] = state
          end
        end

        Mcp::Tools.success(job_id: job.id, depends_on_job_ids: job_ids, depends_on_epic_ids: epic_ids, dependencies: rows)
      end

      def dependency_payload(dependency)
        {
          id: dependency.id,
          depends_on_job_id: dependency.depends_on_job_id,
          depends_on_epic_id: dependency.depends_on_epic_id,
          satisfaction_mode: dependency.satisfaction_mode,
          required_deployment_stage_name: dependency.required_deployment_stage_name
        }.compact
      end

      def job_scope_for(user)
        user.admin? ? Job.visible_to(user, scope: Job.all) : Job.visible_to(user)
      end

      def epic_scope_for(user)
        user.admin? ? Epic.all : Epic.accessible_to(user)
      end
    end
  end
end
