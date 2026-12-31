require "rails_helper"

RSpec.describe Steps::PostImplementationReview do
  let_it_be(:job) { Factories.job_with_run }
  let(:workflow) { job.latest_workflow }
  let(:step) { Step.create!(workflow: workflow, kind: "post_implementation_review", position: 100) }
  let(:run) { Run.create!(job: job, step: step, trigger_kind: workflow.trigger_kind) }
  let(:handler) { described_class.new(run) }
  let(:workspace) { prepared_step_workspace(workflow, setup: true, path: Pathname.new("/tmp/workspace")) }

  around do |example|
    snapshot = Syrus::PluginRegistry.boot_snapshot
    example.run
  ensure
    Syrus::PluginRegistry.restore(snapshot) if snapshot
  end

  before do
    allow(handler).to receive(:workspace).and_return(workspace)
  end

  it "skips without invoking an agent when no enabled provider requests review" do
    expect(handler).not_to receive(:run_agent)

    handler.call

    expect(job.job_logs.last.chunk).to include("no enabled providers requested review notes")
  end

  it "keeps a manual retry warning open when its provider is no longer enabled" do
    workflow.set_artifact!("post_implementation_review_retry", { "warning_id" => 123 })

    expect { handler.call }.to raise_error(
      Steps::Base::CannotProceed,
      "no enabled provider is available to retry post-implementation review"
    )
  end

  it "invokes the agent with provider prompt sections and required tools" do
    provider = Class.new do
      include Syrus::Plugin::PostImplementationReviewProvider

      def self.review_needed?(job:, trigger_kind:)
        trigger_kind == "initial"
      end

      def self.prompt_sections(job:, workflow:, run:)
        [ "Provider review prompt for #{job.repository.slug}." ]
      end

      def self.required_mcp_tools(job:, workflow:, run:)
        [ "submit_review_notes" ]
      end
    end
    register_contributions(
      name: "post_implementation_review_spec_provider",
      version: "1.0.0",
      contributes: { post_implementation_review_provider: provider }
    )

    expect(handler).to receive(:run_agent) do |prompt:, max_turns:, required_mcp_tools:, enforce_required_mcp_tools:, **|
      expect(prompt).to include("Provider review prompt")
      expect(max_turns).to eq(described_class::TURN_BUDGET)
      expect(required_mcp_tools).to eq([ "submit_review_notes" ])
      expect(enforce_required_mcp_tools).to be(true)
    end

    handler.call

    expect(run.reload.prompt).to include("Provider review prompt")
  end

  it "fails clearly when a required review-note tool is missing or uncalled" do
    provider = Class.new do
      include Syrus::Plugin::PostImplementationReviewProvider

      def self.review_needed?(job:, trigger_kind:) = true
      def self.required_mcp_tools(job:, workflow:, run:) = [ "submit_review_notes" ]
    end
    register_contributions(
      name: "post_implementation_review_failure_spec_provider",
      version: "1.0.0",
      contributes: { post_implementation_review_provider: provider }
    )

    result = AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false, is_error: false,
                                         outcome: "success", final_text: "done", session_id: nil)
    allow_any_instance_of(AgentProviders.for(run.agent_provider || workflow.agent_provider)).to receive(:run).and_return(result)

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) do |error|
      expect(error.problem.code).to eq("missing_required_tool_call")
      expect(error.evidence).to include(tools: include("submit_review_notes"))
    end
  end

  it "resolves the source warning after a successful manual retry" do
    provider = Class.new do
      include Syrus::Plugin::PostImplementationReviewProvider
      def self.review_needed?(job:, trigger_kind:) = true
    end
    register_contributions(
      name: "post_implementation_review_retry_spec_provider",
      version: "1.0.0",
      contributes: { post_implementation_review_provider: provider }
    )
    warning = WorkflowWarning.create!(
      job: job, workflow: workflow, step: step,
      kind: PostImplementationReviewFailure::KIND,
      title: "Review failed", severity: "medium", state: "pending"
    )
    workflow.set_artifact!("post_implementation_review_retry", { "warning_id" => warning.id })
    allow(handler).to receive(:run_agent)

    handler.call

    expect(warning.reload).to be_dismissed
    expect(warning.evidence).to include(
      "resolution" => "retry_succeeded",
      "retry_workflow_id" => workflow.id,
      "retry_run_id" => run.id
    )
  end
end
