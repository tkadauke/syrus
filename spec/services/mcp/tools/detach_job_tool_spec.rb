require "rails_helper"

RSpec.describe Mcp::Tools::DetachJobTool do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:repository) { Factories.repository(user: admin, default_branch: "main") }
  let_it_be(:chat) { ChatSession.create!(user: admin, repository: repository) }
  let_it_be(:job) { Factories.job_record(user: admin, repository: repository, issue_number: 10068, pr_number: 10068, branch_name: "syrus/child", state: "implemented") }
  let(:context) { { chat_session: chat } }
  let(:plan) do
    {
      "job_id" => job.id,
      "workflow_ids" => [ 44 ],
      "pr_number" => 10068,
      "current_branch_head" => "a" * 40,
      "live_pr_base" => "syrus/parent",
      "inferred_parent_job_id" => 10066,
      "former_parent_head" => "b" * 40,
      "owned_patch_base_sha" => "c" * 40,
      "destination_base" => "main",
      "commits_to_preserve" => [ { "sha" => "a" * 40, "message" => "owned change" } ],
      "patches_to_preserve" => [ { "path" => "app/example.rb", "status" => "modified", "patch" => "@@" } ],
      "expected_topology" => { "parent_job_id" => nil, "pr_base" => "main", "branch" => "syrus/child" }
    }
  end

  before do
    allow(JobDetachPlan).to receive(:for).and_call_original
    allow(JobDetachPlan).to receive(:for).with(job, hash_including(destination_base: "main")).and_return(plan)
  end

  it "returns diagnosis evidence without creating a pending action for dry-run" do
    response = described_class.call(job_id: job.id, destination_base: "main", dry_run: true, server_context: context)

    expect(response).to be_a(MCP::Tool::Response)
    expect(chat.pending_actions.where(action: "detach_job")).to be_empty
    expect(JSON.parse(response.content.first.fetch(:text))).to include("plan" => plan, "dry_run" => true)
  end

  it "requires a reason and creates an operator-confirmed repair request" do
    message = ChatMessage.create!(chat_session: chat, role: "assistant", content: {})
    server_context = context.merge(current_message: message)

    response = described_class.call(job_id: job.id, destination_base: "main", reason: "Repair accidental stack parent.", server_context: server_context)

    expect(response).to be_a(MCP::Tool::Response)
    action = chat.pending_actions.find_by!(action: "detach_job")
    expect(action).to have_attributes(reason: "Repair accidental stack parent.", state: "pending")
    expect(action.payload).to include("job_id" => job.id, "destination_base" => "main", "plan" => plan)
  end
end
