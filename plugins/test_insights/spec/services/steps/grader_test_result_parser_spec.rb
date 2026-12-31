require "rails_helper"
require "tmpdir"

RSpec.describe "Steps::Grader :test_result_parser plugin integration" do
  let_it_be(:job) { Factories.job }
  let(:workflow) { job.workflows.last }

  after { Syrus::PluginRegistry.reset! }

  def make_step(junit_output: "output/results.json")
    Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 99,
      details: {
        "name" => "go-tests",
        "command" => "true",
        "required" => true,
        "timeout_minutes" => 1,
        "junit_output" => junit_output
      }
    )
  end

  around do |example|
    Dir.mktmpdir("syrus-grader-plugin") do |dir|
      @ws_path = Pathname.new(dir)
      system("git", "init", "-q", @ws_path.to_s)
      example.run
    end
  end

  def handler_for(step)
    run = step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", iteration: step.iteration)
    h = Steps::Grader.new(run)
    workspace = WorkflowWorkspace.new(workflow)
    allow(workspace).to receive(:path).and_return(@ws_path)
    allow(workspace).to receive(:setup) # The temporary checkout is already prepared.
    allow(h).to receive(:workspace).and_return(workspace)
    [ h, run ]
  end

  def stub_parsed_run(total: 3, passed: 2, failed: 1, skipped: 0, errors: 0)
    test_case = JunitXmlParser::ParsedCase.new(
      name: "TestFoo", suite_name: "go_pkg", file_path: nil,
      status: "failed", duration_ms: 42,
      output: nil, failure_message: "assertion failed", failure_backtrace: nil
    )
    JunitXmlParser::ParsedRun.new(
      total_count: total, passed_count: passed, failed_count: failed,
      skipped_count: skipped, error_count: errors,
      duration_ms: 150,
      cases: [ test_case ]
    )
  end

  def parser_provider
    Class.new do
      def self.can_parse?(**) = false
      def self.call(**) = nil
    end.tap do |provider|
      allow(provider).to receive(:can_parse?).and_call_original
      allow(provider).to receive(:call).and_call_original
    end
  end

  def register_parser(name, provider)
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
      name: name,
      version: "1.0.0",
      provides: { "test_insights:parser" => provider }
    )
  end

  context "when a plugin parser matches" do
    it "uses the plugin parser's output instead of JUnit XML" do
      parsed = stub_parsed_run
      plugin = parser_provider
      output_path = @ws_path.join("output/results.json")
      FileUtils.mkdir_p(output_path.dirname)
      output_path.write('{"test":"data"}')

      allow(plugin).to receive(:can_parse?).with(hash_including(output_path: output_path)).and_return(true)
      allow(plugin).to receive(:call).with(hash_including(output_path: output_path)).and_return(parsed)
      register_parser("test-parser", plugin)

      step = make_step
      handler, run = handler_for(step)

      expect { handler.call }
        .to change(TestInsights::TestRun, :count).by(1)
        .and change(TestInsights::TestCase, :count).by(1)

      tr = TestInsights::TestRun.find_by!(run: run, grader_name: "go-tests")
      expect(tr).to have_attributes(
        total_count: 3,
        passed_count: 2,
        failed_count: 1
      )
    end

    it "does not attempt JUnit XML parsing when a plugin matches" do
      parsed = stub_parsed_run
      plugin = parser_provider
      output_path = @ws_path.join("output/results.json")
      FileUtils.mkdir_p(output_path.dirname)
      output_path.write("not xml at all")

      allow(plugin).to receive(:can_parse?).with(hash_including(output_path: output_path)).and_return(true)
      allow(plugin).to receive(:call).with(hash_including(output_path: output_path)).and_return(parsed)
      register_parser("test-parser", plugin)

      step = make_step
      handler, run = handler_for(step)

      handler.call
      expect(TestInsights::TestRun.find_by!(run: run).test_cases.sole.name).to eq("TestFoo")
      expect(run.job_logs.pluck(:chunk).join).not_to include("JunitXmlParser")
    end

    [
      [ "UTF-8 text", "test café passed\n" ],
      [ "BOM-prefixed output", "\uFEFFtest output\n" ]
    ].each do |description, content|
      it "offers #{description} to plugin parsers when the output is not XML" do
        parsed = stub_parsed_run
        plugin = parser_provider
        output_path = @ws_path.join("output/results.txt")
        FileUtils.mkdir_p(output_path.dirname)
        output_path.binwrite(content.encode(Encoding::UTF_8))

        allow(plugin).to receive(:can_parse?).with(hash_including(output_path: output_path)).and_return(true)
        allow(plugin).to receive(:call).with(hash_including(output_path: output_path)).and_return(parsed)
        register_parser("text-parser", plugin)

        step = make_step(junit_output: "output/results.txt")
        handler, run = handler_for(step)

        expect { handler.call }.to change(TestInsights::TestRun, :count).by(1)
        expect(TestInsights::TestRun.find_by!(run: run, grader_name: "go-tests").total_count).to eq(3)
      end
    end

    it "parses JUnit-looking XML with JunitXmlParser before asking plugin text parsers" do
      plugin = parser_provider
      output_path = @ws_path.join("output/rspec-junit.xml")
      FileUtils.mkdir_p(output_path.dirname)
      output_path.write(<<~XML)
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites name="rspec" tests="3" failures="1" errors="0" skipped="0" time="1.23">
          <testsuite name="spec/models/widget_spec.rb" tests="3" failures="1" errors="0" skipped="0" time="1.23">
            <testcase classname="spec/models/widget_spec.rb" name="Widget validates its name" time="0.10"/>
            <testcase classname="spec/models/widget_spec.rb" name="Widget computes its price" time="0.20"/>
            <testcase classname="spec/models/widget_spec.rb" name="Widget applies discounts" file="spec/models/widget_spec.rb" time="0.93">
              <failure message="expected: 10">
        Failures:

          1) Widget applies discounts
             Failure/Error: expect(widget.price).to eq(10)

               expected: 10
                    got: 12

             # ./spec/models/widget_spec.rb:42:in `block'

        Finished in 1.23 seconds
        3 examples, 1 failure
              </failure>
            </testcase>
          </testsuite>
        </testsuites>
      XML

      register_parser("text-parser", plugin)

      step = make_step(junit_output: "output/rspec-junit.xml")
      handler, run = handler_for(step)

      expect { handler.call }
        .to change(TestInsights::TestRun, :count).by(1)
        .and change(TestInsights::TestCase, :count).by(3)

      expect(plugin).not_to have_received(:can_parse?).with(hash_including(output_path: output_path))
      expect(plugin).not_to have_received(:call).with(hash_including(output_path: output_path))
      test_run = TestInsights::TestRun.find_by!(run: run, grader_name: "go-tests")
      expect(test_run).to have_attributes(total_count: 3, passed_count: 2, failed_count: 1)
      expect(test_run.test_cases.failed.sole).to have_attributes(
        name: "Widget applies discounts",
        suite_name: "spec/models/widget_spec.rb",
        file_path: "spec/models/widget_spec.rb",
        failure_message: "expected: 10"
      )
    end
  end

  context "when a plugin's can_parse? returns false" do
    it "falls through to JUnit XML parsing" do
      plugin = parser_provider
      output_path = @ws_path.join("output/results.json")
      FileUtils.mkdir_p(output_path.dirname)

      junit_xml = <<~XML
        <testsuite name="Suite" tests="1">
          <testcase classname="Suite" name="passes" time="0.1"/>
        </testsuite>
      XML
      # A leading comment bypasses XML sniffing so the plugin actually declines.
      output_path.write("<!-- report -->\n#{junit_xml}")

      allow(plugin).to receive(:can_parse?).with(hash_including(output_path: output_path)).and_return(false)
      register_parser("test-parser", plugin)

      step = make_step
      handler, run = handler_for(step)

      expect { handler.call }.to change(TestInsights::TestRun, :count).by(1)
      expect(plugin).not_to have_received(:call).with(hash_including(output_path: output_path))
      expect(plugin).to have_received(:can_parse?).with(hash_including(output_path: output_path)).at_least(:once)
      expect(TestInsights::TestRun.find_by!(run: run, grader_name: "go-tests").total_count).to eq(1)
    end
  end

  context "when a plugin's return value violates the TestResultParser contract" do
    it "logs the parser class name and the exception, and does not fail the grader" do
      # A Hash (the pre-fix RspecParser shape) does not respond to #total_count,
      # #cases, etc. — this reproduces the exact NoMethodError contract mismatch
      # that used to be silently swallowed.
      bad_return_value = { "status" => "passed" }
      plugin = parser_provider
      output_path = @ws_path.join("output/results.json")
      FileUtils.mkdir_p(output_path.dirname)
      output_path.write("not xml at all")

      allow(plugin).to receive(:can_parse?).with(hash_including(output_path: output_path)).and_return(true)
      allow(plugin).to receive(:call).with(hash_including(output_path: output_path)).and_return(bad_return_value)
      allow(plugin).to receive(:to_s).and_return("BadContractParser")
      register_parser("bad-parser", plugin)

      step = make_step
      handler, run = handler_for(step)

      expect { handler.call }.not_to raise_error
      expect(TestInsights::TestRun.where(run: run, grader_name: "go-tests")).not_to exist

      log_text = run.reload.job_logs.order(:sequence).pluck(:chunk).join
      expect(log_text).not_to include("JunitXmlParser")
      expect(log_text).to include("BadContractParser")
      expect(log_text).to include("NoMethodError")
    end
  end

  context "when multiple plugins are registered" do
    it "uses the first matching plugin and skips the rest" do
      parsed = stub_parsed_run(total: 5, passed: 5, failed: 0)

      plugin_a = parser_provider
      plugin_b = parser_provider
      plugin_c = parser_provider

      output_path = @ws_path.join("output/results.json")
      FileUtils.mkdir_p(output_path.dirname)
      output_path.write("{}")

      allow(plugin_a).to receive(:can_parse?).with(hash_including(output_path: output_path)).and_return(false)
      allow(plugin_b).to receive(:can_parse?).with(hash_including(output_path: output_path)).and_return(true)
      allow(plugin_b).to receive(:call).with(hash_including(output_path: output_path)).and_return(parsed)
      allow(plugin_c).to receive(:can_parse?).with(hash_including(output_path: output_path)).and_return(true)
      allow(plugin_c).to receive(:call).with(hash_including(output_path: output_path)).and_return(stub_parsed_run)

      register_parser("parser-a", plugin_a)
      register_parser("parser-b", plugin_b)
      register_parser("parser-c", plugin_c)

      step = make_step
      handler, run = handler_for(step)

      expect { handler.call }.to change(TestInsights::TestRun, :count).by(1)
      expect(TestInsights::TestRun.find_by!(run: run, grader_name: "go-tests").total_count).to eq(5)
      expect(plugin_a).not_to have_received(:call).with(hash_including(output_path: output_path))
      expect(plugin_c).not_to have_received(:call).with(hash_including(output_path: output_path))
    end
  end

  context "when no plugins are registered" do
    it "falls back to JUnit XML parsing" do
      output_path = @ws_path.join("output/results.json")
      FileUtils.mkdir_p(output_path.dirname)

      junit_xml = <<~XML
        <testsuite name="Suite" tests="2">
          <testcase classname="Suite" name="a" time="0.1"/>
          <testcase classname="Suite" name="b" time="0.2"/>
        </testsuite>
      XML
      output_path.write(junit_xml)

      step = make_step
      handler, run = handler_for(step)

      expect { handler.call }.to change(TestInsights::TestRun, :count).by(1)
      expect(TestInsights::TestRun.find_by!(run: run, grader_name: "go-tests").total_count).to eq(2)
    end
  end

  describe "JUnit XML detection" do
    it "treats an unexpected read failure as non-XML" do
      path = @ws_path.join("unreadable.txt")
      allow(path).to receive(:binread).and_raise(IOError, "read failed")

      expect(TestInsights::Subscribers.junit_xml?(path, "txt")).to be(false)
    end
  end
end
