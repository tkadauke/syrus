require "rails_helper"

RSpec.describe OperatorBriefing::GenerateRunStep do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository, kind: "briefing_generate", issue_number: nil, priority: "low") }
  let(:workflow) { OperatorBriefing::Workflow.instantiate(job: job) }
  let(:step) { workflow.steps.find_by!(kind: "briefing_generate_run") }
  let(:run) { Factories.run(job: job, user: user, step: step, trigger_kind: "briefing_generate", agent_provider: user.agent_provider) }

  let(:submit_block) { true }

  before do
    PluginRecord.find_or_create_by!(name: "agent_memory").update!(enabled: true, disableable: true)
    PluginRecord.find_or_create_by!(name: "operator_briefing").update!(enabled: true, disableable: true)
    @briefing = OperatorBriefing::Briefing.create!(
      job: job,
      repository: repository,
      owner_user: user,
      window_start: 1.day.ago,
      window_end: 1.hour.from_now
    )
    workspace = StepWorkspace.for(step, run: run)
    allow(workspace).to receive(:setup)
    allow(StepWorkspace).to receive(:for).and_call_original
    allow(StepWorkspace).to receive(:for).with(step, hash_including(run: run)).and_return(workspace)
    allow_any_instance_of(AgentProviders.for(run.agent_provider)).to receive(:run) do |_, **options|
      @invocation = options
      if submit_block
        revision = @briefing.revisions.sole
        expect(revision.content_blocks).to be_empty
        revision.append_block!("kind" => "narrative", "payload" => { "text" => "Summary" })
      end
      AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false, is_error: false,
                                  outcome: "success", final_text: "Done", session_id: nil)
    end
  end

  it "creates a revision and invokes the agent with briefing instructions" do
    described_class.new(run).call

    revision = @briefing.revisions.sole
    expect(revision.generation_run).to eq(run)
    expect(revision.content_blocks.sole.dig("payload", "text")).to eq("Summary")
    expect(run.reload.prompt).to include("read_briefing_git_diff", "list_briefing_recent_workflows", "submit_briefing_block")
    expect(@invocation).to include(
      prompt: include(run.prompt),
      max_turns: described_class::GENERATION_TURN_BUDGET,
      required_mcp_tools: %w[submit_briefing_block]
    )
  end

  it "includes source preferences in the generation prompt" do
    OperatorBriefing::SourcePreference.seed_for_user!(user)
    OperatorBriefing::SourcePreference.create!(
      user: user,
      source_key: "jobs",
      enabled: false,
      weight: 1.0,
      suggested_by: "user",
      confirmed_at: Time.current
    )
    described_class.new(run).call

    revision = @briefing.revisions.sole
    expect(revision.content_blocks.sole.dig("payload", "text")).to eq("Summary")
    expect(run.reload.prompt).to include("Enabled sources:", "Disabled sources: jobs")
  end

  it "loads user preference memories into the generation prompt" do
    AgentMemory::Entry.create!(
      user: user,
      kind: "user_pref",
      scope: "global",
      content: "Operator prefers fewer spend items.",
      confidence: 0.9
    )
    described_class.new(run).call

    expect(run.reload.prompt).to include("Operator prefers fewer spend items.")
  end

  context "when the agent submits no blocks" do
    let(:submit_block) { false }

    it "fails if the synthesis agent does not stream any blocks" do
      expect { described_class.new(run).call }.to raise_error(Steps::Base::StepFailed) do |error|
        expect(error.problem.code.to_s).to eq("missing_required_tool_call")
        expect(error.evidence).to include(tool: "submit_briefing_block")
      end
    end
  end
end
