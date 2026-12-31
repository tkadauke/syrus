require "rails_helper"
require_relative "../../support/browser_review_workspace"

RSpec.describe RunPreAdmissionSkip do
  let_it_be(:job) { Factories.job(issue_title: "Add search UI", issue_body: "Update search filters.") }
  let(:workflow) { job.workflows.last }
  let(:implement_step) { workflow.steps.find_by!(kind: "implement") }
  let(:implement_run) do
    Run.create!(job: job, step: implement_step, trigger_kind: "initial", state: "succeeded")
  end
  let(:review_step) do
    Step.create!(
      workflow: workflow,
      kind: "visual_review",
      position: 100,
      iteration: 1,
      state: "queued"
    )
  end
  let(:run) { Run.create!(job: job, step: review_step, trigger_kind: "initial", state: "queued") }
  include_context "browser review workspace"

  before do
    allow(WorkflowWorkspace).to receive(:path_for).and_call_original
    allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(workspace_path)
    GitRunner.new.run("init", "-q", chdir: workspace_path.to_s)
    workspace_path.join(".syrus.yml").write(<<~YAML)
      visual_review:
        enabled: true
        when_files_changed:
          - "{app/frontend,plugins/global_search/app/frontend}/**/*"
    YAML
    implement_step.update!(state: "succeeded")
  end

  it "admits visual review when the full job diff matches even if the latest scoped diff does not" do
    implement_run.update!(
      agent_diff: <<~DIFF,
        diff --git a/plugins/global_search/app/frontend/routes/Search.tsx b/plugins/global_search/app/frontend/routes/Search.tsx
        +<SearchFilters />
        diff --git a/app/services/search_filter.rb b/app/services/search_filter.rb
        +filter
      DIFF
      step_agent_diff: <<~DIFF
        diff --git a/app/services/search_filter.rb b/app/services/search_filter.rb
        +filter
      DIFF
    )

    result = described_class.call(run: run)

    expect(result).not_to be_skip
  end

  it "admits visual review for a file directly inside a brace-expanded pattern directory" do
    implement_run.update!(
      agent_diff: <<~DIFF
        diff --git a/app/frontend/index.ts b/app/frontend/index.ts
        +export const search = true
      DIFF
    )

    result = described_class.call(run: run)

    expect(result).not_to be_skip
  end

  it "admits visual review from the cumulative branch diff when the latest iteration only touched docs" do
    docs_diff = "diff --git a/docs/readme.md b/docs/readme.md\n+docs\n"
    implement_run.update!(agent_diff: docs_diff, step_agent_diff: docs_diff)
    allow(WorkflowWorkspace).to receive(:base_ref_for).and_call_original
    allow(WorkflowWorkspace).to receive(:base_ref_for).with(job, workflow: workflow).and_return("origin/parent-branch")
    commit_review_files({ "app/frontend/routes/Search.tsx" => "search", "docs/readme.md" => "docs" }, base: "origin/parent-branch")

    expect(described_class.call(run: run)).not_to be_skip
  end

  it "skips a docs-only child when only its parent changed the frontend" do
    allow(WorkflowWorkspace).to receive(:base_ref_for).and_call_original
    allow(WorkflowWorkspace).to receive(:base_ref_for).with(job, workflow: workflow).and_return("origin/parent-branch")
    commit_review_files({ "docs/readme.md" => "docs" }, base: "origin/parent-branch", parent_path: "app/frontend/routes/Search.tsx")

    expect(described_class.call(run: run)).to have_attributes(skip?: true, reason: "visual_review_when_files_changed_no_match")
  end

  it "skips when the cumulative branch diff has no matching files" do
    commit_review_files({ "docs/readme.md" => "docs" })

    expect(described_class.call(run: run)).to be_skip
  end
end
