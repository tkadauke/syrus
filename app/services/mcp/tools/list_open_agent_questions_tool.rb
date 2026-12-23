require "mcp"

module Mcp::Tools
  class ListOpenAgentQuestionsTool < MCP::Tool
    tool_name "list_open_agent_questions"
    description "List open operator questions from workflow runs visible to the current user."

    input_schema(
      properties: {
        job_id: { type: "integer", description: "Optional Job id filter." },
        limit: { type: "integer", minimum: 1, maximum: 100, description: "Maximum results; defaults to 20." }
      }
    )

    class << self
      def call(server_context:, job_id: nil, limit: 20)
        user = McpToolContext.from_server_context(server_context).owner_chat.user
        limit = Integer(limit, exception: false).to_i.clamp(1, 100)
        scope = AgentQuestion.active.where.not(run_id: nil).joins(run: :job).merge(Job.visible_to(user)).preload(run: [ :job, { step: :workflow } ])
        scope = scope.where(jobs: { id: job_id }) if job_id

        Mcp::Tools.success(questions: scope.limit(limit).map { |question| payload(question) })
      end

      private

      def payload(question)
        run = question.run
        job = run.job
        workflow = run.step&.workflow
        {
          id: question.id,
          job_id: job.id,
          job: job.slug,
          job_title: job.issue_title,
          job_state: job.state,
          job_url: "/jobs/#{job.id}",
          run_id: run.id,
          run_url: "/admin/runs/#{run.id}/transcript",
          workflow_id: workflow&.id,
          workflow_url: (workflow && "/admin/workflows/#{workflow.id}"),
          step_id: run.step_id,
          step_kind: run.step&.kind,
          asked_at: question.asked_at,
          times_out_at: question.times_out_at,
          questions: question.questions_payload
        }
      end
    end
  end
end
