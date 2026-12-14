require "rails_helper"

RSpec.describe Adjudicators::GraderFailureSafety do
  describe ".failure_explained_by_tests?" do
    let(:run) { instance_double(Run) }
    let(:test_cases) { [ { "suite_name" => "Widget", "name" => "works" } ] }

    def grader_step(details)
      instance_double(Step, details: details)
    end

    def stub_providers(*providers)
      allow(TestEvidenceLookup).to receive(:test_evidence_providers).and_return(providers)
    end

    it "delegates an ordinary test exit to capable evidence providers" do
      incapable_provider = Module.new
      capable_provider = class_double("TestEvidenceProvider")
      allow(capable_provider).to receive(:grader_failure_explained_by_tests?).and_return(true)
      stub_providers(incapable_provider, capable_provider)

      result = described_class.failure_explained_by_tests?(
        grader_step: grader_step("exit_code" => 1),
        run: run,
        grader_name: "rspec",
        test_cases: test_cases
      )

      expect(result).to be(true)
      expect(capable_provider).to have_received(:grader_failure_explained_by_tests?).with(
        run: run,
        grader_name: "rspec",
        failed_test_cases: test_cases
      )
    end

    it "does not consult providers for a non-test exit or timeout" do
      provider = class_double("TestEvidenceProvider")
      allow(provider).to receive(:grader_failure_explained_by_tests?)
      stub_providers(provider)

      non_test_exit = described_class.failure_explained_by_tests?(
        grader_step: grader_step("exit_code" => 2), run: run, grader_name: "rspec", test_cases: test_cases
      )
      timeout = described_class.failure_explained_by_tests?(
        grader_step: grader_step("exit_code" => 1, "timed_out" => true),
        run: run,
        grader_name: "rspec",
        test_cases: test_cases
      )

      expect(non_test_exit).to be(false)
      expect(timeout).to be(false)
      expect(provider).not_to have_received(:grader_failure_explained_by_tests?)
    end

    it "fails closed when an evidence provider raises" do
      provider = class_double("TestEvidenceProvider")
      allow(provider).to receive(:grader_failure_explained_by_tests?).and_raise("unavailable")
      stub_providers(provider)

      result = described_class.failure_explained_by_tests?(
        grader_step: grader_step("exit_code" => 1), run: run, grader_name: "rspec", test_cases: test_cases
      )

      expect(result).to be(false)
    end
  end

  describe ".changed_test_files" do
    let(:workflow) { instance_double(Workflow) }
    let(:workspace) { Pathname.new(Dir.mktmpdir) }
    let(:test_cases) do
      [
        { "file_path" => "spec/changed_spec.rb" },
        { "file_path" => "spec/unchanged_spec.rb" },
        { "file_path" => "spec/changed_spec.rb" },
        { "file_path" => nil }
      ]
    end

    after { FileUtils.remove_entry(workspace) if workspace.exist? }

    it "returns only failing test files changed from the base revision" do
      git = instance_double(GitRunner)
      allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(workspace)
      allow(GitRunner).to receive(:new).and_return(git)
      allow(git).to receive(:run)
        .with("diff", "--name-only", "#{'a' * 40}...HEAD", chdir: workspace.to_s)
        .and_return("spec/changed_spec.rb\napp/models/widget.rb\n")

      result = described_class.changed_test_files(workflow: workflow, base_sha: "a" * 40, test_cases: test_cases)

      expect(result).to eq([ "spec/changed_spec.rb" ])
    end

    it "returns the unique supplied paths without running Git when no base revision is available" do
      expect(GitRunner).not_to receive(:new)

      result = described_class.changed_test_files(workflow: workflow, base_sha: nil, test_cases: test_cases)

      expect(result).to eq([ "spec/changed_spec.rb", "spec/unchanged_spec.rb" ])
    end

    it "conservatively returns the supplied paths when the workspace is absent or Git fails" do
      missing_workspace = workspace.join("missing")
      allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(missing_workspace)

      absent_result = described_class.changed_test_files(
        workflow: workflow, base_sha: "a" * 40, test_cases: test_cases
      )

      git = instance_double(GitRunner)
      allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(workspace)
      allow(GitRunner).to receive(:new).and_return(git)
      git_error = GitRunner::GitError.new([ "git", "diff" ], 1, "diff failed")
      allow(git).to receive(:run).and_raise(git_error)

      error_result = described_class.changed_test_files(
        workflow: workflow, base_sha: "a" * 40, test_cases: test_cases
      )

      expected = [ "spec/changed_spec.rb", "spec/unchanged_spec.rb" ]
      expect(absent_result).to eq(expected)
      expect(error_result).to eq(expected)
    end
  end
end
