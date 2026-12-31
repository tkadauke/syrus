require "rails_helper"
require "tmpdir"

RSpec.describe Steps::CodingHandoffFix do
  let_it_be(:user)       { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job)        { Factories.job(repository: repository, branch_name: "syrus/chat-1-handoff-99") }
  let(:workflow)   { Workflows::CodingHandoff.instantiate(job: job, artifacts: artifacts) }
  let(:step)       { coding_handoff_fix_step }
  let(:run) do
    step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      iteration: step.iteration
    )
  end
  let(:handler)    { described_class.new(run) }
  let(:artifacts) do
    {
      "coding_handoff" => {
        "source_branch" => "chat/work",
        "handoff_branch" => "syrus/chat-1-handoff-99",
        "head_sha" => "abc123",
        "base_sha" => "def456",
        "changed_files" => [ "app/models/job.rb" ]
      }
    }
  end

  around do |ex|
    Dir.mktmpdir("syrus-coding-handoff-fix") do |dir|
      @ws_path = Pathname.new(dir)
      ex.run
    end
  end

  before do
    fake_ws = instance_double(
      WorkflowWorkspace,
      setup: nil,
      path: @ws_path,
      branch_name: "syrus/chat-1-handoff-99"
    )
    allow(handler).to receive(:workspace).and_return(fake_ws)
    allow(handler).to receive(:run_agent)
    allow(handler).to receive(:commit_agent_changes)
    allow(handler).to receive(:assert_branch_history_intact!)
    allow(handler).to receive(:diff_against_default).and_return("diff --git a/app/models/job.rb b/app/models/job.rb\n+ok")
    allow(handler).to receive(:diff_against_sha).and_return("diff --git a/app/models/job.rb b/app/models/job.rb\n+ok")
    allow(handler).to receive(:head_sha).and_return("fed789")
    allow(handler).to receive(:recent_branch_commits).and_return([
      { sha: "abcdef123456", subject: "Implement from chat" }
    ])

    stub_request(:get, "https://api.github.com/repos/#{repository.slug}/issues/#{job.issue_number}")
      .to_return(body: { title: "Repair handoff", body: "Keep the committed handoff behavior." }.to_json, headers: { "Content-Type" => "application/json" })
  end

  it "builds and persists the coding handoff repair prompt with grader feedback" do
    workflow.set_artifact!("iterations", [
      [
        {
          "name" => "rspec",
          "required" => true,
          "status" => "failed",
          "exit_code" => 1,
          "output" => "expected handoff repair to pass"
        }
      ]
    ])

    handler.call

    expect(run.reload.prompt).to include("Coding Mode handoff repair")
    expect(run.prompt).to include("acme/widgets")
    expect(run.prompt).to include("syrus/chat-1-handoff-99")
    expect(run.prompt).to include("abc123")
    expect(run.prompt).to include("rspec")
    expect(run.prompt).to include("expected handoff repair to pass")
  end

  it "appends needs_work adversarial_review/visual_review findings to the prompt" do
    workflow.set_artifact!("adversarial_review_iterations", [
      { "iteration" => 1, "verdict" => "needs_work", "critique" => "The rescue clause swallows a real error." },
      { "iteration" => 2, "verdict" => "approved", "critique" => "Looks fine now." }
    ])
    workflow.set_artifact!("visual_review_iterations", [
      { "iteration" => 1, "verdict" => "needs_work", "critique" => "The button overlaps the header on mobile." }
    ])

    handler.call

    prompt = run.reload.prompt
    expect(prompt).to include("An independent adversarial-review agent examined the previous iteration")
    expect(prompt).to include("The rescue clause swallows a real error.")
    expect(prompt).not_to include("Looks fine now.")
    expect(prompt).to include("An independent visual-QA agent drove a browser")
    expect(prompt).to include("The button overlaps the header on mobile.")
  end

  it "commits through the shared agentic change path and captures the diff" do
    diff = <<~DIFF
      diff --git a/app/models/job.rb b/app/models/job.rb
      index e69de29..7898192 100644
      --- a/app/models/job.rb
      +++ b/app/models/job.rb
      @@ -0,0 +1 @@
      +ok
    DIFF
    allow(handler).to receive(:diff_against_sha).and_return(diff)
    expect(handler).to receive(:commit_agent_changes).with("Syrus coding handoff grader fix")
    expect(handler).to receive(:assert_branch_history_intact!)

    handler.call

    expect(run.reload.agent_diff).to eq("diff --git a/app/models/job.rb b/app/models/job.rb\n+ok")
    expect(run.head_sha).to eq("fed789")
    expect(workflow.reload.artifact("latest_coding_handoff_fix")).to include(
      "run_id" => run.id,
      "step_id" => step.id,
      "head_sha" => "fed789",
      "visual_review" => include("status" => "not_reviewed_after_latest_fix")
    )
    expect(workflow.artifact("latest_coding_handoff_fix")["patch_id"]).to be_present
  end

  def coding_handoff_fix_step
    workflow.steps.find_by(kind: "coding_handoff_fix") || begin
      grader_collect = workflow.steps.find_by!(kind: "grader_collect")
      Step.create!(
        workflow: workflow,
        kind: "coding_handoff_fix",
        position: grader_collect.position + 1,
        iteration: 2,
        loop_id: grader_collect.loop_id
      )
    end
  end
end
