require "rails_helper"

RSpec.describe "Workflow merged PR guard" do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job) do
    Factories.job(user: user, repository: repository, issue_number: 42,
                  pr_number: 7, branch_name: "syrus/issue-42-1")
  end

  before do
    stub_request(:get, "https://api.github.com/repos/#{repository.slug}/pulls/7").to_return_json(body: { merged: true })
    # A cached open PR must never let an already merged branch run again.
    allow_any_instance_of(GithubClient).to receive(:pull_request).and_wrap_original do |original, *args, **options|
      if options[:bypass_cache]
        original.call(*args, **options)
      else
        Struct.new(:merged).new(false)
      end
    end
  end

  it "succeeds a new workflow and closes the job when the PR already merged" do
    workflow = job.workflows.last
    run = workflow.first_step.runs.first

    RunJob.perform_now(run.id)

    workflow.reload
    first, *downstream = workflow.steps.order(:position)
    expect(workflow.state).to eq("succeeded")
    expect(first).to have_attributes(kind: "prepare", state: "succeeded")
    expect(downstream.map(&:kind)).to include(*%w[implement summarize pr_open])
    expect(downstream).to all(be_skipped)
    expect(run.reload.state).to eq("succeeded")
    expect(job.reload.state).to eq("closed")
    expect(job.closure_reason).to eq("pr_merged")
    expect(run.job_logs.pluck(:chunk).join("\n")).to include("pull request already merged")
  end

  it "succeeds the rebase workflow without rebasing when the PR already merged" do
    expect(::AutoRebase).not_to receive(:new)

    workflow = Workflows::Rebase.instantiate(job: job)
    run = StepDispatcher.start_workflow(workflow)

    RunJob.perform_now(run.id)

    workflow.reload
    first, *downstream = workflow.steps.order(:position)
    expect(workflow.state).to eq("succeeded")
    expect(first).to have_attributes(kind: "auto_rebase", state: "succeeded")
    expect(downstream.map(&:kind)).to include(*%w[agent_rebase force_push])
    expect(downstream).to all(be_skipped)
    expect(run.reload.state).to eq("succeeded")
    expect(job.reload.state).to eq("closed")
    expect(job.closure_reason).to eq("pr_merged")
    expect(run.job_logs.pluck(:chunk).join("\n")).to include("pull request already merged")
  end
end
