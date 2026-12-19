require "mcp"

module Coworkers
  class RunJobTool < MCP::Tool
    MAX_PROMPT_LENGTH = 16_000
    MAX_LABEL_LENGTH = 120

    tool_name "run_coworker_job"
    description "Immediately run one bounded coworker background task and return its result to this chat."
    input_schema(
      properties: {
        prompt: { type: "string", maxLength: MAX_PROMPT_LENGTH },
        label: { type: "string", maxLength: MAX_LABEL_LENGTH },
        after_run: { type: "string", enum: %w[quiet wake], description: "Post only, or also queue one follow-up turn. Defaults to quiet." }
      },
      required: %w[prompt]
    )

    class << self
      def call(prompt:, server_context:, label: nil, after_run: "quiet")
        chat = server_context.fetch(:chat_session)
        destination = Coworkers::BackgroundRunDestination.for_launch!(chat)
        link = Coworkers::Chat.includes(:coworker).find_by!(chat_session_id: destination.id)
        coworker = link.coworker
        instructions = prompt.to_s.strip
        title = label.to_s.strip.presence || instructions.tr("\n", " ").truncate(80)
        raise ArgumentError, "prompt is required" if instructions.blank?
        raise ArgumentError, "prompt is too long" if instructions.length > MAX_PROMPT_LENGTH
        raise ArgumentError, "label is too long" if label.to_s.length > MAX_LABEL_LENGTH
        raise ArgumentError, "unknown after_run policy" unless %w[quiet wake].include?(after_run.to_s)
        repository = coworker.workspace_repository
        raise ArgumentError, "workspace repository is unavailable" unless repository
        raise ArgumentError, "repository write access is required" unless Syrus::Host::RepositoryAccess.write?(coworker.owner_user, repository)

        Coworkers::OperationLock.with(coworker, wait: 30) do
          coworker.reload
          launch(coworker:, destination:, repository:, instructions:, title:, after_run:)
        end
      rescue Coworkers::BackgroundRunDestination::Invalid, Coworkers::OperationLock::Busy,
             ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound, ArgumentError => error
        Syrus::Host::McpTools.invalid(error.message)
      end

      private

      def launch(coworker:, destination:, repository:, instructions:, title:, after_run:)
        job = Syrus::Host::Jobs.create!(
          user: coworker.owner_user, repository:, kind: "coworker_task", priority: "low",
          origin: "coworkers", origin_id: coworker.id.to_s,
          issue_title: "Coworker task: #{title}", issue_body: instructions, issue_number: nil
        )
        job.advance_after_triage! if job.may_advance_after_triage?
        workflow = Syrus::Host::WorkLauncher.instantiate(
          kind: "coworker_run", job: job,
          artifacts: {
            Coworkers::BackgroundRunDestination::ARTIFACT => destination.id,
            "coworker_one_off_after_run" => after_run.to_s
          }
        )
        Syrus::Host::WorkLauncher.start!(workflow, prompt: instructions)
        Syrus::Host::McpTools.success(
          job_id: job.id, job_slug: job.slug, workflow_id: workflow.id, workflow_slug: workflow.slug,
          chat_session_id: destination.id, chat_slug: "CHAT-#{destination.id}"
        )
      end
    end
  end
end
