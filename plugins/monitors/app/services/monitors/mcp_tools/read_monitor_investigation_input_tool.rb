require "mcp"

module Monitors
  module McpTools
    class ReadMonitorInvestigationInputTool < MCP::Tool
      extend InvestigationToolSupport

      tool_name "read_monitor_investigation_input"

      description <<~DESC
        Read what the monitor recorded about the failure you are investigating. Without arguments it returns the
        confirmed failure and the list of sections. Pass a section (version, failing_run, confirmation_repeats,
        last_passing_run, flake_history, revisions) to read it in full: every step result with expected and actual
        values, timings, request and response, browser console and network logs, script logs and stacks, the
        variables with secrets redacted, the repeats, the last passing run, the flake history, the revisions and
        the deploys in between. Pass an artifact_id to read one artifact; a screenshot is returned as an image.
      DESC

      input_schema(
        properties: {
          section: { type: "string", enum: Investigations::Input::SECTIONS, description: "Section to read in full." },
          artifact_id: { type: "integer", description: "Artifact to read, from a step result's artifacts." }
        }
      )

      class << self
        def call(server_context:, section: nil, artifact_id: nil)
          investigation = investigation_of(server_context)
          return refusal_response([ Refusal.new(:investigation_unknown) ]) unless investigation

          input = Investigations::Input.new(investigation.incident)
          return read_artifact(investigation, artifact_id) if artifact_id
          return Syrus::Host::McpTools.success(input.overview) if section.nil?
          return Syrus::Host::McpTools.invalid("unknown section #{section.inspect}") unless Investigations::Input::SECTIONS.include?(section.to_s)

          Syrus::Host::McpTools.success(section: section.to_s, data: input.section(section))
        end

        private

        def read_artifact(investigation, artifact_id)
          monitor_id = investigation.incident.monitor_id
          results = StepResult.where(run_id: Run.where(monitor_id: monitor_id).select(:id))
          artifact = Artifact.where(step_result_id: results.select(:id)).find_by(id: artifact_id)
          return refusal_response([ Refusal.new(:evidence_reference_unknown, kind: "artifact", id: artifact_id) ]) unless artifact

          if ArtifactKinds.fetch(artifact.kind)&.binary
            content = [ { type: "image", data: Base64.strict_encode64(artifact.payload_blob), mimeType: artifact.content_type.presence || "image/png" } ]
            return MCP::Tool::Response.new(content)
          end

          Syrus::Host::McpTools.success(id: artifact.id, kind: artifact.kind, content: artifact.content.to_s.byteslice(0, RunInspection::INLINE_TEXT_BYTES).to_s.scrub)
        end
      end
    end
  end
end
