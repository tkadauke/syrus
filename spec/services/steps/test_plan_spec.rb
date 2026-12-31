require "rails_helper"

RSpec.describe Steps::TestPlan do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) do
    Factories.job(
      repository: repository,
      issue_title: "Add durable test plans",
      issue_body: "Users need review checks."
    )
  end
  let(:workflow) { Workflows::Initial.instantiate(job: job) }
  let(:implement_step) { workflow.steps.find_by!(kind: "implement") }
  let!(:implement_run) do
    Run.create!(job: job, step: implement_step, trigger_kind: "initial", state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
  end
  let(:test_plan_step) { workflow.steps.find_by!(kind: "test_plan") }
  let(:run) do
    Run.create!(job: job, step: test_plan_step, trigger_kind: "initial").tap { |r| r.start!; r.save! }
  end
  let(:handler) { described_class.new(run) }

  before do
    fake_ws = prepared_step_workspace(workflow, setup: true, path: Pathname.new("/tmp/workspace"))
    allow(handler).to receive(:workspace).and_return(fake_ws)
  end

  it "skips the agent call when the implement step already called submit_test_plan" do
    workflow.set_artifact!("test_plan", { steps: [ "Run bin/rspec" ], notes: nil })

    expect(handler).not_to receive(:run_agent)
    handler.call
  end

  it "skips before requiring an implement session when the test plan is already submitted" do
    implement_run.destroy!
    workflow.set_artifact!("test_plan", { steps: [ "Run bin/rspec" ], notes: nil })

    expect(handler).not_to receive(:run_agent)
    expect { handler.call }.not_to raise_error
  end

  it "sets the test-plan prompt, invokes the agent with a short turn budget, and verifies the artifact" do
    expect(handler).to receive(:run_agent) do |prompt:, max_turns:, required_mcp_tools:|
      expect(prompt).to include("submit_test_plan")
      expect(max_turns).to eq(described_class::TEST_PLAN_TURN_BUDGET)
      expect(required_mcp_tools).to eq(%w[submit_test_plan])
      workflow.set_artifact!("test_plan", { steps: [ "Run bin/rspec" ], notes: nil })
    end

    handler.call

    expect(run.reload.prompt).to include("submit_test_plan")
  end

  it "raises StepFailed when the agent does not call submit_test_plan" do
    allow(handler).to receive(:run_agent)

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
      expect(error.problem.code).to eq("missing_required_tool_call")
      expect(error.evidence).to include(tool: "submit_test_plan")
    end
  end

  it "writes a fallback test plan when the MCP sidecar is unavailable" do
    allow(handler).to receive(:run_agent).and_raise(
      Steps::Base::StepFailed.new("sidecar unavailable", problem_code: "mcp_sidecar_failure")
    )

    expect { handler.call }.not_to raise_error

    artifact = workflow.reload.artifact("test_plan")
    expect(artifact["steps"]).to include("Review the PR diff and summary for the intended behavior.")
    expect(artifact["steps"]).to include("Run the required Syrus graders for this repository.")
    expect(artifact["notes"]).to include("MCP sidecar was unavailable")
  end

  it "includes materialized grader commands in the fallback test plan" do
    Step.create!(
      workflow: workflow,
      kind: "grader",
      position: test_plan_step.position,
      state: "succeeded",
      details: {
        "name" => "rspec",
        "command" => "bundle exec rspec",
        "required" => true
      }
    )
    allow(handler).to receive(:run_agent).and_raise(
      Steps::Base::StepFailed.new("sidecar unavailable", problem_code: "mcp_sidecar_failure")
    )

    handler.call

    expect(workflow.reload.artifact("test_plan")["steps"]).to include("Run rspec: `bundle exec rspec`")
  end

  it "retries without provider resume when Codex resume state is unavailable" do
    workflow.set_artifact!("summary", "Implemented durable fallback context.")
    implement_run.update!(agent_diff: "diff --git a/app.rb b/app.rb\n+puts 'fallback'\n")
    calls = []
    allow(handler).to receive(:run_agent) do |**kwargs|
      calls << kwargs
      if calls.one?
        raise Steps::Base::StepFailed.new("agent reported error", problem_code: "agent_resume_unavailable")
      end

      workflow.set_artifact!("test_plan", { steps: [ "Run bin/rspec" ], notes: nil })
    end

    handler.call

    expect(calls.size).to eq(2)
    expect(calls.first).not_to include(resume_session_id: nil)
    expect(calls.second).to include(resume_session_id: nil)
    expect(calls.second[:prompt]).to include("original agent session is not available to resume")
    expect(calls.second[:prompt]).to include("Add durable test plans")
    expect(calls.second[:prompt]).to include("Users need review checks.")
    expect(calls.second[:prompt]).to include("Implemented durable fallback context.")
    expect(calls.second[:prompt]).to include("+puts 'fallback'")
  end

  def expect_session(expected)
    allow_any_instance_of(AgentProviders.for(run.agent_provider)).to receive(:invoke) do |_, resume_session_id:, **|
      throw :session, resume_session_id
    end
    expect { handler.call }.to throw_symbol(:session, expected)
  end

  it "resumes from the succeeded implement session" do
    ProviderSession.create!(resumable: implement_run, session_id: "implement-thread", transcript_jsonl: "{}\n")

    expect_session("implement-thread")
  end

  it "honors the no-resume retry marker instead of falling back to the implement session" do
    ProviderSession.create!(resumable: implement_run, session_id: "implement-thread", transcript_jsonl: "{}\n")
    run.update!(parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)

    expect_session(nil)
  end

  context "for coding handoff workflows" do
    let(:workflow) do
      Workflow.create!(
        job: job,
        trigger_kind: "coding_handoff",
        artifacts: { "test_plan" => { "steps" => [], "notes" => nil } }
      )
    end
    let!(:implement_run) { nil }
    let(:test_plan_step) { Step.create!(workflow: workflow, kind: "test_plan", position: 0) }

    it "uses captured artifacts instead of invoking a fresh test-plan agent" do
      expect(handler).not_to receive(:run_agent)

      handler.call
    end

    it "fails loudly if the coding handoff did not capture test-plan artifacts" do
      workflow.update!(artifacts: {})

      expect(handler).not_to receive(:run_agent)
      expect {
        handler.call
      }.to raise_error(Steps::Base::StepFailed)
      expect(run.reload.prompt).to be_blank
    end
  end
end
