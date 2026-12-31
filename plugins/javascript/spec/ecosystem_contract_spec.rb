require "rails_helper"
require "tmpdir"
require "syrus/plugin/test_kit"

RSpec.describe JavaScript::Ecosystem do
  subject { described_class }

  let(:repo_context) { Syrus::Plugin::Context::RepoContext.new(repo_path: Rails.root.to_s) }
  let(:empty_repo_context) { Syrus::Plugin::Context::RepoContext.new(repo_path: nil) }
  let(:workspace_context) { Syrus::Plugin::Context::WorkspaceContext.new(workspace_path: Rails.root.to_s) }
  let(:empty_workspace_context) { Syrus::Plugin::Context::WorkspaceContext.new(workspace_path: nil) }
  let(:grader_context) { Syrus::Plugin::Context::GraderContext.new(name: "other", command: "true", workspace_path: Rails.root.to_s) }

  it_behaves_like "a valid ecosystem provider",
    plugin: "javascript",
    provider: "JavaScript::Ecosystem",
    contexts: lambda {
      {
        detect_prepare: repo_context,
        grade_candidates: repo_context,
        grader_diagnostics: grader_context,
        review_criteria: repo_context,
        autofix: workspace_context,
        dependency_audit: workspace_context,
        focused_tests: grader_context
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
        focused_tests: grader_context
      }
    }

  it "routes grade detection through the repository context" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "vitest.config.ts"), "")
      result = described_class.grade_candidates(Syrus::Plugin::Context::RepoContext.new(repo_path: dir))
      expect(result).to include(include(name: "vitest", evidence: "vitest.config.ts"))
    end
  end

  it "routes grader diagnostics through the grader context" do
    Dir.mktmpdir do |dir|
      reports = Pathname.new(dir).join(".syrus/eslint-json")
      reports.mkpath
      reports.join("report.json").write(JSON.generate([
        { filePath: "src/widget.js", messages: [ { ruleId: "no-undef", message: "missing variable", line: 3 } ] }
      ]))
      context = Syrus::Plugin::Context::GraderContext.new(name: "lint", command: "npx eslint", workspace_path: dir)

      expect(described_class.grader_diagnostics(context)).to include("src/widget.js:3: no-undef: missing variable\n")
    end
  end

  it "returns the dependency-audit plan selected by changed files" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "package-lock.json"), "{}")
      context = Syrus::Plugin::Context::WorkspaceContext.new(
        workspace_path: dir, changed_files: [ "nested/package-lock.json" ]
      )
      plan = described_class.dependency_audit(context)
      expect(plan).to have_attributes(
        lockfiles: include("yarn.lock", "pnpm-lock.yaml", "package-lock.json"),
        command: "npm audit --json", label: "JavaScript"
      )
      unrelated = Syrus::Plugin::Context::WorkspaceContext.new(workspace_path: dir, changed_files: [ "README.md" ])
      expect(described_class.dependency_audit(unrelated)).to be_nil
    end
  end

  it "recognizes Vitest by command and names the focused report after the custom grader" do
    context = Syrus::Plugin::Context::GraderContext.new(
      name: "unit", command: "npx vitest run", failed_cases: [ { "file_path" => "src/a.test.ts" } ],
      base_retry: { "strategy" => "plugin" }, project_path: "component", operation: :command
    )
    command = described_class.focused_tests(context)
    expect(command).to start_with("cd component &&")
    expect(command).to include("npx vitest run", "--outputFile.junit=../.syrus/grade-output/unit-junit.xml")
    expect(command).to end_with("src/a.test.ts")
  end
end

RSpec.describe JavaScript::PrettierEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "javascript", provider: "JavaScript::PrettierEcosystem",
    contexts: -> { { autofix: Syrus::Plugin::Context::WorkspaceContext.new(workspace_path: Rails.root.to_s) } },
    decline_contexts: -> { { autofix: Syrus::Plugin::Context::WorkspaceContext.new(workspace_path: nil) } }
end

RSpec.describe JavaScript::VitestEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "javascript", provider: "JavaScript::VitestEcosystem",
    contexts: -> { { grader_types: Syrus::Plugin::Context::GraderContext.new(config: {}, default_failures: "fail") } },
    decline_contexts: -> { { grader_types: Syrus::Plugin::Context::GraderContext.new } }

  it "routes typed grader configuration through the grader context" do
    context = Syrus::Plugin::Context::GraderContext.new(config: { "required" => false }, default_failures: "strict")
    steps = described_class.grader_types(context)
    expect(steps).to include(have_attributes(name: "vitest"))
    expect(steps).to all(have_attributes(required: false, failures: "strict"))
  end
end
