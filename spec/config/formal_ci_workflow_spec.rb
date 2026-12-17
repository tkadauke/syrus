require "rails_helper"
require "open3"

# Formal CI and the `formal` grader in .syrus.yml run one script,
# bin/check-formal, so what GitHub checks and what a Syrus Job is graded on
# cannot drift apart (formal/INTEGRATION.md, layer 7).
RSpec.describe "Formal CI workflow" do
  let(:workflow) { YAML.load_file(Rails.root.join(".github/workflows/formal-ci.yml")) }
  let(:steps) { workflow.fetch("jobs").fetch("lean").fetch("steps") }
  let(:script) { Rails.root.join("bin/check-formal").read }

  it "runs for changes to the Lean models and the script on pull requests and main" do
    triggers = workflow.fetch(true) { workflow.fetch("on") }

    expect(triggers.dig("pull_request", "paths")).to include("formal/**", "plugins/*/formal/**", "bin/check-formal")
    expect(triggers.dig("push", "paths")).to include("formal/**", "bin/check-formal")
    expect(triggers.dig("push", "branches")).to eq([ "main" ])
  end

  it "checks the models with bin/check-formal" do
    expect(steps.map { |step| step["run"].to_s.strip }).to include("bin/check-formal")
  end

  it "grades Syrus Jobs with the same script when a model changes" do
    grader = YAML.load_file(Rails.root.join(".syrus.yml")).fetch("grade").find { |entry| entry["name"] == "formal" }

    expect(grader).to include("run" => "bin/check-formal")
    expect(grader.fetch("phases")).to include("review", "landing", "ci")
    expect(grader.fetch("when_files_changed")).to include("formal/**", "plugins/*/formal/**", "bin/check-formal")
  end

  it "builds every plugin's package and regenerates every fixture" do
    expect(script).to include("plugins/*/formal/lakefile.toml").and include("formal/regenerate-fixtures")
  end

  # Lean reports a `sorry` or an `admit` as "declaration uses `sorry`"; the
  # script reads the build logs for that, so the words in a comment do not
  # fail it. (A source grep did: a docstring saying "admit" turned main red.)
  describe "the unfinished-proof guard" do
    let(:guard) { script[/^if grep -hE "declaration uses.*?^fi$/m] }

    def run_guard(log)
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "core.log"), log)
        _out, _err, status = Open3.capture3({ "logs" => dir }, "bash", "-e", "-c", "logs=$logs\n#{guard}")
        status.exitstatus
      end
    end

    it "fails when Lean reports a declaration that uses sorry" do
      expect(run_guard("SyrusModel/X.lean:3:8: warning: declaration uses `sorry`\n")).to eq(1)
      expect(run_guard("SyrusModel/X.lean:3:8: warning: declaration uses 'sorry'\n")).to eq(1)
    end

    it "passes when the only mentions of admit or sorry are prose" do
      expect(run_guard("Four small decisions that admit, refuse or end work; no sorry here\n")).to eq(0)
    end
  end

  it "fails when a build fails, even though its output is piped through tee" do
    expect(script).to include('return "${PIPESTATUS[0]}"').and include("set -euo pipefail")
  end
end
