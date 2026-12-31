require "rails_helper"
require "tmpdir"

# The fixture enumerates the four evidence classes and both historical-flaky
# verdicts. Collection mechanics are outside the model, but each decision is
# made by the production Ruby methods: BaseRevisionRetry#call,
# KnownFlakyFailure.adjudicate, and the Grader acceptance path.
RSpec.describe "GraderFailureAcceptance model conformance" do
  cases = FormalConformance.cases("grader_failure_acceptance")

  let_it_be(:repository) { Factories.repository(known_flaky_failure_dismissal_enabled: true) }
  let_it_be(:job) { Factories.job(repository: repository) }
  let_it_be(:workflow) { job.workflows.first }
  let(:failed_case) do
    {
      "suite_name" => "spec/models/widget_spec.rb",
      "name" => "Widget fails",
      "file_path" => "spec/models/widget_spec.rb",
      "identity" => "spec/models/widget_spec.rb\0Widget fails"
    }
  end
  let_it_be(:step) do
    Step.create!(
      workflow: workflow, kind: "grader", position: 99, state: "failed",
      details: { "name" => "rspec", "command" => "bin/rspec-fast", "required" => true }
    )
  end
  let_it_be(:run) do
    step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed", iteration: step.iteration)
  end

  around do |example|
    Dir.mktmpdir("grader-acceptance-conformance") do |dir|
      @workspace_path = Pathname.new(dir).join("steps/1")
      FileUtils.mkdir_p(@workspace_path)
      example.run
    end
  end

  def base_retry_result(evidence)
    strategy = evidence == "full_command_failed" ? "full_command" : "plugin"
    step.update!(details: step.details.merge("base_retry" => { "strategy" => strategy }))
    check = BaseRevisionRetry.new(
      workflow: workflow, grader_step: step, base_sha: "b" * 40,
      failed_cases: [ failed_case ], log: ->(_message) { }
    )
    allow(check).to receive(:base_is_candidate_revision?).and_return(false)
    allow(check).to receive(:workspace_path).and_return(@workspace_path)
    allow(check).to receive(:materialize_base_checkout!) do |path|
      FileUtils.mkdir_p(path)
      "linked"
    end

    if evidence == "none"
      allow(check).to receive(:focused_command).and_return(nil)
    elsif evidence == "full_command_failed"
      allow(check).to receive(:run_command) do |_command, _path, output|
        output << "command failed\n"
        BaseRevisionRetry::CommandExecution.new(
          result: instance_double(Process::Status, success?: false), skip_reason: nil
        )
      end
    else
      allow(check).to receive(:focused_command).and_return("bin/rspec-fast spec/models/widget_spec.rb")
      allow(check).to receive(:run_command) do |_command, path, output, **|
        name = evidence == "per_test_same" ? "Widget fails" : "Another test fails"
        junit = path.join(".syrus/rspec-junit/base.xml")
        FileUtils.mkdir_p(junit.dirname)
        junit.write(<<~XML)
          <testsuite name="spec/models/widget_spec.rb">
            <testcase classname="spec/models/widget_spec.rb" file="spec/models/widget_spec.rb" name="#{name}">
              <failure message="failure">failure</failure>
            </testcase>
          </testsuite>
        XML
        output << "1 example, 1 failure\n"
        BaseRevisionRetry::CommandExecution.new(
          result: instance_double(Process::Status, success?: false), skip_reason: nil
        )
      end
    end

    check.call
  end

  def flaky_verdict(same_commit_flip)
    allow(Adjudicators::KnownFlakyFailure).to receive(:confirmed_tests_for).and_return([
      {
        suite_name: failed_case["suite_name"], name: failed_case["name"], score: 0.2,
        failed_count: 1, total_count: 5, failure_signature: "failure",
        consecutive_failures: 0, persistent_failure: false, mostly_failing: false,
        same_code_flip: same_commit_flip, confirmed_flaky: same_commit_flip
      }
    ])
    Adjudicators::KnownFlakyFailure.adjudicate(
      problem: Problem[:grader_failure], workflow: workflow, step: step, base_sha: "b" * 40
    )
  end

  cases.each do |example|
    evidence = example.fetch("base_evidence")
    flip = example.fetch("same_commit_flip")

    it "matches Ruby for #{evidence} with same-commit flip #{flip}" do
      retry_result = base_retry_result(evidence)
      verdict = flaky_verdict(flip)

      expect(retry_result.inherited).to eq(example.fetch("base_inherited"))
      expect(verdict.dismiss?).to eq(example.fetch("flaky_dismissed"))

      handler = Steps::Grader.new(run)
      allow(handler).to receive(:base_revision_sha).and_return("b" * 40)
      allow(TestEvidenceLookup).to receive(:failed_test_cases_for).with(run, "rspec").and_return([ failed_case ])
      allow(BaseRevisionRetry).to receive(:call).and_return(retry_result)
      accepted = handler.send(
        :accept_failure_by_base_retry?, name: "rspec",
        definition: step.details.merge("failures" => "allow_inherited")
      )

      expect(accepted).to eq(example.fetch("accepted"))
    end
  end
end
