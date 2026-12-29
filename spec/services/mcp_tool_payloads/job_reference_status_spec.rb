require "rails_helper"

RSpec.describe McpToolPayloads::JobReferenceStatus do
  it "classifies only visible closed references permitted in this context" do
    Factories.user(admin: true)
    user = Factories.user
    repo = Factories.repository(user: user)
    visible = Factories.job_record(repository: repo, state: "closed", closure_reason: "pr_merged")
    excluded = Factories.job_record(repository: repo, issue_number: 43, state: "closed", closure_reason: "repair_exhausted")
    private_job = Factories.job_record(repository: Factories.repository, state: "closed", closure_reason: "pr_merged")
    context = McpToolContext.new(surface: :chat, role: AgentRole::CHAT_PLANNER, user: user, allowed_job_ids: [ visible.id, private_job.id ])
    rows = [ visible, excluded, private_job ].map { |job| { id: job.id, state: "closed" } }
    rows << { id: visible.id, state: "running" }

    described_class.add!(rows, context: context)

    expect(rows.first.fetch(:work_status)).to eq(state: "closed", effective_state: "merged", outcome: "merged")
    rows.drop(1).each { |row| expect(row).not_to have_key(:work_status) }
  end
end
