require "mcp"

module Mcp::Tools
  # MCP tool for the implementing agent to start the target application as
  # a background process in the workflow runner container. Delegates the
  # actual dev-server-start/health-check plumbing to PreviewProcessLauncher
  # (shared with SyrusBrowser::RuntimeSessionProvider) keyed by this Run's
  # id, so a repeat call within the same Run reuses the already-running
  # process instead of double-spawning.
  #
  # State is tracked in AgentPreviewRegistry for the lifetime of the sidecar
  # process. Sidecar#run registers an at_exit hook that kills all tracked
  # processes when the step ends.
  class StartPreviewTool < MCP::Tool
    tool_name "start_preview"

    description <<~DESC
      Start the target application as a background process in the workflow runner
      container. Runs the configured seed command (if any), spawns the app on the
      requested port, polls the health check path for the configured preview
      timeout from .syrus.yml (60 seconds by default), then returns the local URL
      and process ID on success. On timeout, the error includes the effective
      timeout, health-check URL, startup-output path, configured app log paths,
      and recent stdout/stderr from the spawned process.

      The preview is auto-killed when the workflow step ends. Call stop_preview when
      you no longer need the app running.
    DESC

    input_schema(
      properties: {
        port: {
          type: "integer",
          description: "TCP port to start the app on. Defaults to 3001."
        },
        project_id: {
          type: "string",
          description: "Affected preview project id to start when the workflow lists multiple project previews. Optional when there is exactly one affected preview project."
        }
      }
    )

    class << self
      def call(port: 3001, project_id: nil, server_context:)
        run = Mcp::Tools.run_from_context(server_context)

        workspace_path = workspace_path_for(run)
        return Mcp::Tools.invalid("no workflow workspace found") unless workspace_path

        project_id = resolve_project_id(run, project_id)
        running = runtime_session_preview(run, workspace_path, project_id)
        return running_preview_response(running, project_id) if running

        result = PreviewProcessLauncher.new(workspace_path, project_id: project_id, run: run).launch!(
          key: preview_key(run, project_id),
          port: port,
          prepared: preview_prepared?(run, project_id)
        )
        log_start(run, result, port) unless result.reused

        MCP::Tool::Response.new([{
          type: "text",
          text: JSON.generate({ url: result.url, pid: result.pid, project_id: result.project_id }.compact)
        }])
      rescue PreviewProcessLauncher::LaunchError => e
        MCP::Tool::Response.new([{ type: "text", text: "Error: #{e.message}" }], error: true)
      rescue StandardError => e
        Rails.logger.error("[SyrusMcp::StartPreviewTool] #{e.class}: #{e.message}")
        MCP::Tool::Response.new([{ type: "text", text: "Error: #{e.message}" }], error: true)
      end

      private

      def workspace_path_for(run)
        step     = run.step
        return nil unless step
        workflow = step.workflow
        return nil unless workflow
        WorkflowWorkspace.path_for(workflow).to_s
      end

      # The app a Runtime Session of this Run already serves from the
      # same checkout. Visual review starts one before the reviewer runs, and
      # a second preview launched in that workspace cannot work: the start
      # script rebuilds the assets the running server is serving and Rails
      # refuses a second server on the same pid file, so the original preview
      # was left on its loading screen and the review was reported blocked.
      # The session lives in another process, so the record is the source of
      # truth, and a port nothing listens on any more means it is gone.
      def runtime_session_preview(run, workspace_path, project_id)
        return nil unless workspace_root_project?(run, project_id)

        run.runtime_sessions.active.where(workspace_ref: workspace_path).order(:id).find do |session|
          url = session.metadata.to_h["url"].presence
          port = session.metadata.to_h["port"]
          url && port && !TcpPortAvailability.available?(port)
        end
      end

      def workspace_root_project?(run, project_id)
        return true if project_id.blank?

        projects = Array(run.step&.workflow&.artifact("visual_review_preview_projects"))
        project = projects.find { |candidate| candidate["id"] == project_id }
        project.nil? || project["path"].to_s.delete_prefix("./").delete_suffix("/").in?(["", "."])
      end

      def running_preview_response(session, project_id)
        metadata = session.metadata.to_h
        MCP::Tool::Response.new([{
          type: "text",
          text: JSON.generate({
            url: metadata["url"], pid: metadata["pid"], project_id: project_id.presence,
            runtime_session: session.display_name,
            note: "This review's Runtime Session already runs this app; use this URL. Do not start it on another port."
          }.compact)
        }])
      end

      def resolve_project_id(run, requested_project_id)
        projects = Array(run.step&.workflow&.artifact("visual_review_preview_projects"))
        requested_project_id = requested_project_id.to_s.strip.presence
        return requested_project_id if projects.empty?

        return projects.first.fetch("id") if requested_project_id.blank? && projects.one?
        if requested_project_id.blank?
          raise PreviewProcessLauncher::LaunchError,
            "multiple affected preview projects are available; pass project_id (#{projects.map { |project| project['id'] }.join(', ')})"
        end

        unless projects.any? { |project| project["id"] == requested_project_id }
          raise PreviewProcessLauncher::LaunchError,
            "project_id #{requested_project_id.inspect} is not an affected preview project for this visual review"
        end

        requested_project_id
      end

      def preview_key(run, project_id)
        project_id.present? ? "#{run.id}:#{project_id}" : run.id
      end

      def preview_prepared?(run, project_id)
        Array(run.step&.workflow&.artifact("visual_review_preview_preparations")).any? do |entry|
          entry.to_h["run_id"].to_i == run.id && entry.to_h["project_id"].to_s == project_id.to_s
        end
      end

      def log_start(run, result, port)
        detail = "[mcp] start_preview: pid=#{result.pid} port=#{port}"
        detail = "#{detail} project_id=#{result.project_id}" if result.project_id.present?
        Mcp::Tools.write_log(run, detail)
      end
    end
  end
end
