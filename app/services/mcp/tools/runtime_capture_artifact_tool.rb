require "mcp"

module Mcp::Tools
  class RuntimeCaptureArtifactTool < MCP::Tool
    extend RuntimeSessionToolSupport

    tool_name "runtime_capture_artifact"

    description <<~DESC
      Capture evidence from a Runtime Session (DOC-17), delegating to the
      provider's snapshot capability and returning the same provider-neutral
      image/artifact metadata as `runtime_snapshot`. `artifact_type` is an
      optional hint some providers may use to pick which kind of evidence to
      capture. Defaults to the chat's primary active session when `session_id`
      is omitted.
    DESC

    input_schema(
      properties: {
        session_id: { description: "Runtime Session id. Defaults to the chat's primary active session." },
        artifact_type: { type: "string", description: "Optional hint for which kind of evidence to capture (e.g. \"screenshot\")." },
        checkpoint_label: { type: "string", description: "Optional short label describing the captured checkpoint." }
      }
    )

    class << self
      def call(session_id: nil, artifact_type: nil, checkpoint_label: nil, server_context:)
        owner, guard = runtime_owner_from(server_context)
        return guard if guard

        session, error = resolve_runtime_session(owner, session_id)
        return error if error

        with_provider_call(
          session, kind: "capture_artifact",
          commit: ->(result) { persist_workflow_capture(owner, session, result, artifact_type: artifact_type, checkpoint_label: checkpoint_label) }
        ) do |provider|
          provider.snapshot(session.id, { artifact_type: artifact_type, checkpoint_label: checkpoint_label }.compact)
        end
      end

      private

      def persist_workflow_capture(owner, session, result, artifact_type:, checkpoint_label:)
        return unless owner.is_a?(Run)

        snapshot = result.to_h.symbolize_keys
        image = Array(snapshot[:content]).find do |block|
          block.to_h.symbolize_keys[:type].to_s == "image"
        end
        # Some providers already store the workflow attachment themselves.
        return if !image && snapshot[:document_id].present?
        raise "runtime capture returned no screenshot" unless image

        image = image.to_h.symbolize_keys
        data = image[:data]
        raise "runtime capture returned an empty screenshot" if data.blank?

        metadata = {
          "runtime_session_id" => session.id,
          "provider_key" => session.provider_key,
          "target_name" => session.metadata.dig("visual_review_target", "name"),
          "checkpoint_label" => checkpoint_label.presence
        }.compact
        response = SyrusMcp::SubmitVisualArtifactTool.call(
          type: artifact_type.presence || "visual_review_runtime_screenshot",
          title: checkpoint_label.presence || "Runtime screenshot",
          image_base64: data,
          content_type: image[:mimeType] || image[:mime_type],
          server_context: { run: owner, runtime_capture: metadata }
        )
        raise "runtime screenshot could not be persisted: #{response.content.first[:text]}" if response.error?
      end
    end
  end
end
