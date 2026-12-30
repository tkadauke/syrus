require "rails_helper"

RSpec.describe SyrusBrowser::VisualReviewWorkerChecks do
  let(:workflow) { Factories.job_with_run.latest_workflow }
  let(:workspace_path) { Pathname.new(Dir.mktmpdir("vr_worker_checks")) }

  before do
    allow(WorkflowWorkspace).to receive(:path_for).and_call_original
    allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(workspace_path)
    workspace_path.join(".syrus.yml").write("{}")
  end

  after { FileUtils.rm_rf(workspace_path) }

  def checks = described_class.call(workflow: workflow)

  it "omits browser when no preview is configured" do
    expect(checks).not_to include("browser")
  end

  it "requires browser when a preview project is available" do
    workspace_path.join(".syrus.yml").write("preview:\n  start: npm run dev\n")

    expect(checks).to include("browser")
  end

  it "requires browser when resolution failed (unsure)" do
    allow(App::VisualReviewProjects).to receive(:call)
      .and_return(App::VisualReviewProjects::Result.new(choices: [], unavailable_reason: "visual_review_project_resolution_failed"))

    expect(checks).to include("browser")
  end

  it "requires browser when explicit runtime targets are configured" do
    workspace_path.join(".syrus.yml").write(<<~YAML)
      visual_review:
        targets:
          - name: Web
            provider: browser
    YAML
    expect(SyrusYml.load_repo(workspace_path).visual_review.targets).to be_present

    expect(checks).to include("browser")
  end

  it "requires browser when the workspace is missing or resolution raises" do
    allow(App::VisualReviewProjects).to receive(:call).and_raise("boom")
    expect(checks).to include("browser")

    FileUtils.rm_rf(workspace_path)
    expect(checks).to include("browser")
  end

  it "is wired as the visual_review worker_checks_resolver" do
    expect(Step::Kind.fetch("visual_review").worker_checks_resolver).to eq("SyrusBrowser::VisualReviewWorkerChecks")
  end
end
