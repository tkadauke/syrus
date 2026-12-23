require "rails_helper"

RSpec.describe SyrusBrowser::VisualReviewWorkerChecks do
  let(:workflow) { Workflow.create!(job: Factories.job, trigger_kind: "initial") }
  let(:workspace_path) { Pathname.new(Dir.mktmpdir("vr_worker_checks")) }

  before do
    allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(workspace_path)
    allow(SyrusYml).to receive(:load_repo).with(workspace_path).and_return(
      instance_double(SyrusYml::Config, visual_review: visual_review)
    )
    allow(App::VisualReviewProjects).to receive(:call).and_return(projects)
  end

  after { FileUtils.rm_rf(workspace_path) }

  let(:visual_review) { nil }
  let(:projects) { App::VisualReviewProjects::Result.new(choices: [], unavailable_reason: "no_preview_configured") }

  def checks = described_class.call(workflow: workflow)

  it "omits browser when no preview is configured" do
    expect(checks).to eq([])
  end

  it "requires browser when a preview project is available" do
    choice = App::VisualReviewProjects::Choice.new(id: "root", label: "r", path: "", owner_config_path: nil, seed_notes: nil, when_files_changed: nil)
    allow(App::VisualReviewProjects).to receive(:call)
      .and_return(App::VisualReviewProjects::Result.new(choices: [ choice ], unavailable_reason: nil))

    expect(checks).to eq([ "browser" ])
  end

  it "requires browser when resolution failed (unsure)" do
    allow(App::VisualReviewProjects).to receive(:call)
      .and_return(App::VisualReviewProjects::Result.new(choices: [], unavailable_reason: "visual_review_project_resolution_failed"))

    expect(checks).to eq([ "browser" ])
  end

  it "requires browser when explicit runtime targets are configured" do
    allow(SyrusYml).to receive(:load_repo).with(workspace_path)
      .and_return(instance_double(SyrusYml::Config, visual_review: instance_double(SyrusYml::VisualReviewConfig, targets: [ :t ])))

    expect(checks).to eq([ "browser" ])
  end

  it "requires browser when the workspace is missing or resolution raises" do
    allow(App::VisualReviewProjects).to receive(:call).and_raise("boom")
    expect(checks).to eq([ "browser" ])

    FileUtils.rm_rf(workspace_path)
    expect(checks).to eq([ "browser" ])
  end

  it "is wired as the visual_review worker_checks_resolver" do
    expect(Step::Kind.fetch("visual_review").worker_checks_resolver).to eq("SyrusBrowser::VisualReviewWorkerChecks")
  end
end
