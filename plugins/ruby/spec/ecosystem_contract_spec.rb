require "rails_helper"
require "tmpdir"
require "syrus/plugin/test_kit"

RSpec.describe Ruby::Ecosystem do
  subject { described_class }

  let(:repo_context) { Syrus::Plugin::Context::RepoContext.new(repo_path: Rails.root.to_s) }
  let(:empty_repo_context) { Syrus::Plugin::Context::RepoContext.new(repo_path: nil) }
  let(:workspace_context) { Syrus::Plugin::Context::WorkspaceContext.new(workspace_path: Rails.root.to_s) }
  let(:empty_workspace_context) { Syrus::Plugin::Context::WorkspaceContext.new(workspace_path: nil) }
  let(:coverage_context) do
    Syrus::Plugin::Context::WorkspaceContext.new(
      workspace_path: Rails.root.to_s,
      artifact_path: Rails.root.join("spec/fixtures/simplecov/resultset.json"),
      format_hint: "simplecov"
    )
  end
  let(:grader_context) { Syrus::Plugin::Context::GraderContext.new(name: "other", command: "true", workspace_path: Rails.root.to_s) }

  it_behaves_like "a valid ecosystem provider",
    plugin: "ruby",
    provider: "Ruby::Ecosystem",
    contexts: lambda {
      {
        detect_prepare: repo_context,
        grade_candidates: repo_context,
        grader_diagnostics: grader_context,
        review_criteria: repo_context,
        autofix: workspace_context,
        dependency_audit: workspace_context,
        focused_tests: grader_context,
        analyze_coverage: coverage_context,
        affected_tests: workspace_context,
        stall_diagnostics: grader_context
      }
    },
    decline_contexts: lambda {
      {
        detect_prepare: empty_repo_context,
        grade_candidates: empty_repo_context,
        grader_diagnostics: grader_context,
        review_criteria: empty_repo_context,
        autofix: empty_workspace_context,
        dependency_audit: Syrus::Plugin::Context::WorkspaceContext.new(workspace_path: nil, changed_files: [ "other.lock" ]),
        focused_tests: grader_context,
        analyze_coverage: empty_workspace_context,
        affected_tests: empty_workspace_context,
        stall_diagnostics: Syrus::Plugin::Context::GraderContext.new(name: "other", command: "true", workspace_path: nil)
      }
    }

  around do |example|
    Dir.mktmpdir("ruby-ecosystem") do |dir|
      @workspace = Pathname(dir)
      example.run
    end
  end

  it "routes grade detection through the repository context" do
    @workspace.join("spec").mkdir
    context = Syrus::Plugin::Context::RepoContext.new(repo_path: @workspace.to_s)

    expect(described_class.grade_candidates(context)).to include(a_hash_including(name: "rspec", evidence: "spec/"))
  end

  it "collects both grader diagnostic providers through the grader context" do
    rspec = @workspace.join(".syrus/rspec-json")
    rubocop = @workspace.join(".syrus/rubocop-json")
    rspec.mkpath
    rubocop.mkpath
    rspec.join("worker.json").write(JSON.generate(examples: [ { status: "failed", full_description: "Widget fails" } ]))
    offense = { location: { line: 7 }, cop_name: "Style/Example", message: "bad style" }
    rubocop.join("report.json").write(JSON.generate(files: [ { path: "widget.rb", offenses: [ offense ] } ]))
    context = Syrus::Plugin::Context::GraderContext.new(
      name: "checks", command: "bin/rspec; bin/rubocop", workspace_path: @workspace.to_s
    )

    expect(described_class.grader_diagnostics(context)).to include("Widget fails\n", "widget.rb:7: Style/Example: bad style\n")
  end

  it "returns the dependency-audit plan selected by changed files" do
    @workspace.join("Gemfile.lock").write("")
    context = Syrus::Plugin::Context::WorkspaceContext.new(
      workspace_path: @workspace.to_s, changed_files: [ "nested/Gemfile.lock" ]
    )

    expect(described_class.dependency_audit(context)).to have_attributes(
      lockfiles: include("Gemfile.lock"), command: "bundle-audit check --update", label: "Ruby"
    )
  end

  it "routes focused-test fields through the grader context" do
    context = Syrus::Plugin::Context::GraderContext.new(
      name: "rspec-ci", command: "bin/rspec-worker", failed_cases: [ { "file_path" => "spec/a_spec.rb" } ],
      base_retry: { "strategy" => "plugin" }, project_path: "component", operation: :command
    )

    expect(described_class.focused_tests(context)).to end_with("bin/rspec-worker --tag ci_only spec/a_spec.rb")
  end

  it "routes coverage artifacts through the workspace context" do
    result = described_class.analyze_coverage(coverage_context)

    expect(result.dig("summary", "lines_pct")).to eq(66.67)
    expect(result.dig("files", "app/models/user.rb", "lines_pct")).to eq(60.0)
  end

  it "routes affected-test fields through the workspace context" do
    @workspace.join("spec/models").mkpath
    @workspace.join("spec/models/widget_spec.rb").write("")
    context = Syrus::Plugin::Context::WorkspaceContext.new(
      workspace_path: @workspace.to_s, changed_files: [ "app/models/widget.rb" ]
    )

    expect(described_class.affected_tests(context)).to eq([ "spec/models/widget_spec.rb" ])
  end
end

RSpec.describe Ruby::RspecEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "ruby", provider: "Ruby::RspecEcosystem",
    contexts: -> { { grader_types: Syrus::Plugin::Context::GraderContext.new(config: {}, default_failures: "fail") } },
    decline_contexts: -> { { grader_types: Syrus::Plugin::Context::GraderContext.new } }

  it "routes typed grader configuration through the grader context" do
    context = Syrus::Plugin::Context::GraderContext.new(
      config: { "name" => "checks", "required" => false, "failures" => "strict" }, default_failures: "strict"
    )
    steps = described_class.grader_types(context)

    expect(steps.map(&:name)).to include("checks", "checks-focused", "checks-ci")
    expect(steps).to all(have_attributes(required: false, failures: "strict", metadata: include("grader_type" => "rspec")))
  end
end

RSpec.describe Ruby::MinitestEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "ruby", provider: "Ruby::MinitestEcosystem",
    contexts: -> { { grader_types: Syrus::Plugin::Context::GraderContext.new(config: {}, default_failures: "fail") } },
    decline_contexts: -> { { grader_types: Syrus::Plugin::Context::GraderContext.new } }

  it "routes typed grader configuration through the grader context" do
    context = Syrus::Plugin::Context::GraderContext.new(
      config: { "name" => "checks", "required" => false, "failures" => "strict" }, default_failures: "warn"
    )
    steps = described_class.grader_types(context)

    expect(steps.map(&:name)).to include("checks", "checks-focused", "checks-ci")
    expect(steps).to all(have_attributes(required: false, failures: "strict", metadata: include("grader_type" => "minitest")))
  end
end
