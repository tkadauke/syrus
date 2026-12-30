require "rails_helper"

RSpec.describe Mcp::Tools::ManualAgenticRunTool do
  let(:admin) { Factories.user(admin: true, email_address: "admin@example.com") }
  let(:repository) { Factories.repository(user: admin) }
  let(:chat_session) { ChatSession.create!(user: admin) }
  let(:job) do
    Factories.job_record(
      user: admin,
      repository: repository,
      state: "implemented",
      branch_name: "syrus/direct-61",
      pr_number: 2561
    )
  end

  def response_text(response)
    response.content.first[:text]
  end

  it "creates a pending confirmation with base, instructions, push, and reason" do
    response = described_class.call(
      job_id: job.id,
      base: "current_pr_branch",
      instructions: "Repair only the failing migration-lint check.",
      reason: "Operator wants a focused repair.",
      server_context: { chat_session: chat_session }
    )
    payload = JSON.parse(response_text(response))
    action = ChatPendingAction.find(payload.fetch("pending_action_id"))

    expect(response).not_to be_error
    expect(action).to have_attributes(
      action: "manual_agentic_run",
      requested_by: "agent",
      reason: "Operator wants a focused repair.",
      repository: nil
    )
    expect(action.payload).to include(
      "job_id" => job.id,
      "base" => "current_pr_branch",
      "instructions" => "Repair only the failing migration-lint check.",
      "push" => true
    )
  end

  it "returns a structured non-500 error for unavailable failed workspaces" do
    response = described_class.call(
      job_id: job.id,
      base: "failed_workflow_workspace",
      instructions: "Inspect the failed workspace.",
      reason: "Operator wants diagnosis.",
      server_context: { chat_session: chat_session }
    )
    payload = JSON.parse(response_text(response))

    expect(response).to be_error
    expect(payload).to include(
      "error" => "failed_workflow_workspace_unavailable",
      "valid_bases" => %w[current_pr_branch fresh_checkout]
    )
    expect(chat_session.pending_actions.where(action: "manual_agentic_run")).to be_empty
  end

  it "confirms by dispatching the manual agentic workflow with audit snapshots" do
    allow(StepDispatcher).to receive(:start_workflow) do |workflow|
      workflow.first_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
    end
    response = described_class.call(
      job_id: job.id,
      base: "current_pr_branch",
      instructions: "Inspect the failing rspec check.",
      reason: "Operator wants focused repair.",
      server_context: { chat_session: chat_session }
    )
    action = ChatPendingAction.find(JSON.parse(response_text(response)).fetch("pending_action_id"))

    expect {
      expect(action.confirm!).to be true
    }.to change { job.workflows.where(trigger_kind: "manual_agentic_run").count }.by(1)

    workflow = action.reload.result
    expect(workflow).to have_attributes(job: job, trigger_kind: "manual_agentic_run")
    expect(RecoveryIntervention.find_by!(resulting_workflow: workflow)).to have_attributes(
      actor_type: "operator", actor_id: admin.id, action: "manual_agentic_run", reason: action.reason
    )
    expect(workflow.artifact("manual_agentic_run_instructions")).to eq("Inspect the failing rspec check.")
    expect(action.before_snapshot).to include("jobs")
    expect(action.after_snapshot).to include("jobs")
    expect(StepDispatcher).to have_received(:start_workflow).with(workflow)
  end

  it "rejects unconfirmed or unverifiable break-glass credential use" do
    response = described_class.call(
      job_id: job.id, base: "current_pr_branch", instructions: "Use gh.",
      reason: "Exceptional provider repair.", github_access: true,
      server_context: { chat_session: chat_session }
    )

    expect(JSON.parse(response_text(response))).to include("error" => "missing_expected_outcomes")
    expect(chat_session.pending_actions.where(action: "manual_agentic_run")).to be_empty
  end

  it "limits the advertised break-glass interface to gh api and Git transport" do
    description = described_class.input_schema_value.to_h.dig(:properties, :github_access, :description)

    expect(description).to include("gh api", "Git transport", "GraphQL-backed gh commands are unavailable")
  end

  it "refuses state authority outside a break-glass repair" do
    response = described_class.call(job_id: job.id, base: "current_pr_branch", instructions: "Inspect.",
      reason: "Repair.", state_mutations: true, server_context: { chat_session: })
    expect(JSON.parse(response_text(response))).to include("error" => "state_mutations_require_github_access")
    expect(chat_session.pending_actions).to be_empty
  end

  it "rejects destructive authority without credential authority" do
    response = described_class.call(
      job_id: job.id, base: "current_pr_branch", instructions: "Close the PR.",
      reason: "Exceptional provider repair.", destructive_github_operations: true,
      server_context: { chat_session: chat_session }
    )

    expect(JSON.parse(response_text(response))).to include("error" => "destructive_access_requires_github_access")
  end

  it "pins the failed workflow at confirmation request time without reading the worker filesystem" do
    repository.update!(installation: Factories.installation(user: admin, account_login: repository.owner), github_repository_id: 12_345)
    failed = Workflow.create!(job:, trigger_kind: "initial", state: "failed", problem_code: "base_moved", last_workspace_hostname: "remote")
    response = described_class.call(job_id: job.id, base: "failed_workflow_workspace", instructions: "Inspect.",
      reason: "Repair.", github_access: true, expected_outcomes: { pull_request: { state: "open" } },
      server_context: { chat_session: })
    parsed = JSON.parse(response_text(response))
    expect(parsed.fetch("message")).to include(failed.slug, "without local edits")
    expect(ChatPendingAction.find(parsed.fetch("pending_action_id")).payload.fetch("failed_workflow_id")).to eq(failed.id)
  end

  it "creates a distinct risk confirmation for scoped break-glass access" do
    # No failed Step remains to retry on this ladder.
    Workflow.create!(job:, trigger_kind: "initial", state: "failed", problem_code: "base_moved")
    installation = Factories.installation(user: admin, account_login: repository.owner)
    repository.update!(installation: installation, github_repository_id: 12_345)

    response = described_class.call(
      job_id: job.id, base: "current_pr_branch", instructions: "Repair the provider state.", state_mutations: true,
      reason: "Deterministic tools cannot express this repair.", github_access: true,
      expected_outcomes: { remote_branch: { name: job.branch_name, sha: "a" * 40 } },
      server_context: { chat_session: chat_session }
    )
    parsed = JSON.parse(response_text(response))
    action = ChatPendingAction.find(parsed.fetch("pending_action_id"))

    expect(parsed.fetch("message")).to include("BREAK-GLASS", repository.slug, installation.account_login, "external write", "gh api", "Git transport")
    expect(parsed.fetch("message")).to include("approve this Job", "release locks", job.branch_name, "#2561")
    expect(PendingActions::ManualAgenticRun.new(action).presentation_detail).to include("approve this Job", "#2561")
    expect(action.payload).to include(
      "state_mutations" => true,
      "publication_target" => ManualAgenticRun.publication_target(job),
      "github_access" => true,
      "destructive_github_operations" => false,
      "expected_outcomes" => { "remote_branch" => { "name" => job.branch_name, "sha" => "a" * 40 } }
    )

    allow(StepDispatcher).to receive(:start_workflow) do |workflow|
      workflow.first_step.runs.create!(job:, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
    end
    expect(action.confirm!).to be(true)
    expect(action.reload.result.artifact("break_glass_state_mutations")).to be(true)
    expect(action.result.artifact("break_glass_publication_target")).to eq(action.payload.fetch("publication_target"))
  end
end
