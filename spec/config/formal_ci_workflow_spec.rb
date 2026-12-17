require "rails_helper"
require "open3"

RSpec.describe "Formal CI workflow" do
  let(:workflow) { YAML.load_file(Rails.root.join(".github/workflows/formal-ci.yml")) }
  let(:steps) { workflow.fetch("jobs").fetch("lean").fetch("steps") }

  it "runs for changes to the Lean models on pull requests and main" do
    triggers = workflow.fetch(true) { workflow.fetch("on") }

    expect(triggers.dig("pull_request", "paths")).to include("formal/**")
    expect(triggers.dig("push", "paths")).to include("formal/**")
    expect(triggers.dig("push", "branches")).to eq([ "main" ])
  end

  it "checks every proof with lake from the formal project" do
    expect(workflow.dig("jobs", "lean", "defaults", "run", "working-directory")).to eq("formal")
    expect(steps.map { |step| step["run"].to_s }).to include(a_string_including("lake build"))
  end

  # Lean reports a `sorry` or an `admit` as "declaration uses `sorry`"; the
  # guard reads the build logs for that, so the words in a comment do not
  # fail it. (A source grep did: a docstring saying "admit" turned main red.)
  describe "the unfinished-proof guard" do
    let(:guard) { steps.find { |step| step["name"] == "No unfinished proofs" }.fetch("run") }

    def run_guard(log)
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "lake-core.log"), log)
        _out, _err, status = Open3.capture3({ "RUNNER_TEMP" => dir }, "bash", "-e", "-c", guard)
        status.exitstatus
      end
    end

    it "fails when Lean reports a declaration that uses sorry" do
      expect(run_guard("SyrusModel/X.lean:3:8: warning: declaration uses `sorry`\n")).to eq(1)
    end

    it "passes when the only mentions of admit or sorry are prose" do
      expect(run_guard("Four small decisions that admit, refuse or end work; no sorry here\n")).to eq(0)
    end

    it "keeps every build log it reads" do
      build_steps = steps.select { |step| step["name"].to_s.start_with?("Check every") }.map { |step| step["run"] }
      expect(build_steps).to all(include("$RUNNER_TEMP/lake-").and(include("pipefail")))
    end
  end
end
