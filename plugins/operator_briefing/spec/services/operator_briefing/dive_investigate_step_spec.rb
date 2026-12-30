require "rails_helper"

RSpec.describe OperatorBriefing::DiveInvestigateStep do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low") }
  let(:workflow) do
    OperatorBriefing::DiveWorkflow.instantiate(
      job: job,
      artifacts: {
        "briefing_dive_context" => {
          "selected_text" => "migration risk",
          "prompt" => "Explain this migration",
          "evidence" => [ { "workflow_id" => 123 } ]
        }
      }
    )
  end
  let(:step) { workflow.steps.find_by!(kind: "briefing_dive_investigate") }
  let(:run) { Factories.run(job: job, user: user, step: step, trigger_kind: "briefing_dive", agent_provider: user.agent_provider) }

  before do
    PluginRecord.find_or_create_by!(name: "operator_briefing").update!(enabled: true, disableable: true)
    workspace = StepWorkspace.for(step, run: run)
    allow(workspace).to receive(:setup)
    allow(StepWorkspace).to receive(:for).and_call_original
    allow(StepWorkspace).to receive(:for).with(step, hash_including(run: run)).and_return(workspace)
    allow_any_instance_of(AgentProviders.for(run.agent_provider)).to receive(:run) do |_, **options|
      @invocation = options
      AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false, is_error: false,
                                  outcome: "success", final_text: "Done", session_id: nil)
    end
  end

  it "invokes the agent with the briefing reader required" do
    described_class.new(run).call

    expect(run.reload.prompt).to include("read_briefing", "migration risk", "Explain this migration")
    expect(@invocation).to include(
      prompt: include(run.prompt),
      required_mcp_tools: %w[read_briefing]
    )
  end
end
