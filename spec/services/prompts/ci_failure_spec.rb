require "rails_helper"

RSpec.describe Prompts::CiFailure do
  let(:issue) { Struct.new(:title, :body).new("Add greeting helper", "Body of the issue.") }
  let(:checks) do
    [
      { name: "test", conclusion: "failure",   html_url: "https://github.com/x/y/runs/1", summary: "RSpec: 1 failure in greet_spec.rb:14" },
      { name: "lint", conclusion: "timed_out", html_url: "https://github.com/x/y/runs/2", summary: "exceeded 10m wall clock" }
    ]
  end

  def build(**overrides)
    described_class.new(
      issue: issue, pr_number: 7, repo_slug: "acme/widgets",
      branch_name: "syrus/issue-42-1", head_sha: "abc1234567890",
      failed_checks: checks,
      **overrides
    )
  end

  it "names the PR, branch, short SHA, and each failing check" do
    out = build.to_s
    expect(out).to include("acme/widgets#7")
    expect(out).to include("syrus/issue-42-1")
    expect(out).to include("abc1234")    # short SHA
    expect(out).to include("test")
    expect(out).to include("lint")
    expect(out).to include("RSpec: 1 failure in greet_spec.rb:14")
    expect(out).to include("exceeded 10m wall clock")
    expect(out).to include("Structured error context:")
  end

  it "caps an oversized issue body" do
    large_issue = Struct.new(:title, :body).new("Large issue", "i" * (described_class::MAX_ISSUE_BODY_BYTES + 1))

    expect(build(issue: large_issue).to_s).to include("[issue body truncated, 1 more bytes]")
  end

  it "tells the agent to fix the failure and not silence it" do
    out = build.to_s
    expect(out).to match(/Do \*\*not\*\* silence them/)
    expect(out).to match(/submit_summary/)
  end

  it "includes operator instructions when provided" do
    out = build(instructions: "Inspect why JOB-765's prior repair left the branch unchanged.").to_s

    expect(out).to include("# Operator instructions")
    expect(out).to include("Inspect why JOB-765's prior repair left the branch unchanged.")
    expect(out.index("# Operator instructions")).to be < out.index("# How to act")
  end

  it "includes Epic context before the failing checks when supplied" do
    epic = Factories.epic(
      title: "Syrus CLI and test planning",
      description: "Keep repairs aligned with the current child Job."
    )

    out = build(epic: epic).to_s

    expect(out).to include("#{epic.slug}: Syrus CLI and test planning")
    expect(out).to include("Do not implement the entire Epic")
    expect(out.index(epic.slug)).to be < out.index("# Failing checks")
  end

  it "shows '(no summary provided)' when GitHub omits a summary" do
    out = build(failed_checks: [ { name: "vague", conclusion: "failure", html_url: "u", summary: nil } ]).to_s
    expect(out).to include("(no summary provided)")
  end

  it "renders a degraded prompt when failed check entries are malformed" do
    out = build(failed_checks: [ nil, "not-a-check" ]).to_s

    expect(out).to include("# Failing checks (1 GitHub check(s)")
    expect(out).to include("No summary provided.")
    expect(out).to include("Fix the failing checks.")
  end

  it "renders a degraded prompt when the PR head SHA is missing" do
    out = build(head_sha: nil).to_s

    expect(out).to include("at `unknown head`")
    expect(out).to include("Fix the failing checks.")
  end

  it "truncates very long summaries" do
    big = "x" * (described_class::MAX_SUMMARY_BYTES + 5_000)
    out = build(
      failed_checks: [ { name: "verbose", conclusion: "failure", html_url: "u", summary: big } ]
    ).to_s
    expect(out).to include("…[truncated]")
    expect(out.bytesize).to be < big.bytesize + 3_000
  end

  it "truncates multibyte summaries by bytes in both rendered and fallback context" do
    big = "€" * (described_class::MAX_SUMMARY_BYTES + 10)

    out = build(failed_checks: [ { name: "verbose", conclusion: "failure", html_url: "u", summary: big } ]).to_s

    rendered_summary = out.match(/GitHub summary:\n(?<summary>.*?)\n\nStructured error context:/m)[:summary]
    context = JSON.parse(out.match(/```json\n(?<json>.*?)\n```/m)[:json])

    expect(rendered_summary).to be_valid_encoding
    expect(rendered_summary.bytesize).to be <= described_class::MAX_SUMMARY_BYTES + "\n…[truncated]".bytesize
    expect(context["error_summary"]).to be_valid_encoding
    expect(context["error_summary"].bytesize).to be <= described_class::MAX_SUMMARY_BYTES + "\n…[truncated]".bytesize
    expect(context["error_block"]).to eq(context["error_summary"])
  end

  it "caps the number of checks rendered" do
    many = Array.new(described_class::MAX_CHECKS + 3) { |i| { name: "check_#{i}", conclusion: "failure", html_url: "u#{i}", summary: "x" } }
    out = build(failed_checks: many).to_s
    expect(out).to include("check_0").and include("check_#{described_class::MAX_CHECKS - 1}")
    expect(out).not_to include("check_#{described_class::MAX_CHECKS + 1}")
  end

  it "names loop-blocking grader failures alongside GitHub checks" do
    out = build(
      failed_checks: [
        { name: "e2e", conclusion: "failure", html_url: "https://github.com/x/y/runs/1", summary: "Playwright failed" }
      ],
      grader_iterations: [
        [
          {
            "name" => "rspec-ci",
            "required" => true,
            "status" => "failed",
            "command" => "bin/rspec-ci",
            "exit_code" => 1,
            "output" => "4197 examples, 27 failures\nFailed examples:\nrspec ./spec/models/user_spec.rb:12"
          }
        ]
      ]
    ).to_s

    expect(out).to include("# Failing checks (1 GitHub check(s), showing up to 5; 1 loop-blocking required grader(s): rspec-ci)")
    expect(out).to include("## e2e — failure")
    expect(out).to include("The repair loop's own graders are the gate")
    expect(out).to include("✗ rspec-ci")
    expect(out).to include("4197 examples, 27 failures")
    expect(out).to include("rspec ./spec/models/user_spec.rb:12")
  end

  it "states when the previous repair attempt produced no repository diff" do
    out = build(
      repair_attempts: [
        { "iteration" => 1, "status" => "success", "diff" => "" }
      ]
    ).to_s

    expect(out).to include("# Previous repair attempts")
    expect(out).to include("Iteration 1: success; produced no repository diff.")
  end

  it "renders parsed CI log context as structured JSON" do
    out = build(failed_checks: [
      {
        name: "rspec",
        conclusion: "failure",
        html_url: "https://github.com/x/y/runs/1",
        summary: "RSpec failed",
        error_context: {
          failing_step: "rspec",
          parser: "rspec",
          error_summary: "12 examples, 1 failure",
          failing_tests: [ "GreetingHelper#greet returns the user's name" ],
          offenses: [],
          error_block: "Failure/Error: expect(greet(\"Ada\")).to eq(\"Hello, Ada\")",
          full_log_url: "https://github.com/x/y/runs/1"
        }
      }
    ]).to_s

    expect(out).to include('"parser": "rspec"')
    expect(out).to include('"failing_tests":')
    expect(out).to include("GreetingHelper#greet returns the user's name")
    expect(out).to include("Full log: https://github.com/x/y/runs/1")
  end

  it "retains the failing tail when structured error context exceeds the prompt bound" do
    failing_tail = "AssertionError: expected true to be false"
    oversized_block = "command header\n#{"x" * (described_class::MAX_ERROR_BLOCK_BYTES + 100)}\n#{failing_tail}"

    out = build(failed_checks: [
      {
        name: "react", conclusion: "failure", html_url: "https://github.com/x/y/runs/1",
        summary: "Tests failed",
        error_context: {
          parser: "vitest", error_summary: "Test Files 1 failed",
          failing_tests: [ "app/frontend/widget.test.tsx" ], error_block: oversized_block
        }
      }
    ]).to_s
    context = JSON.parse(out.match(/```json\n(?<json>.*?)\n```/m)[:json])

    expect(context["error_block"]).to start_with("...[truncated]\n")
    expect(context["error_block"]).to include(failing_tail)
    expect(context["error_block"]).not_to include("command header")
    expect(context["error_block"].bytesize).to be <= described_class::MAX_ERROR_BLOCK_BYTES + "...[truncated]\n".bytesize
  end

  it "renders mapped target context with concrete repair suggestions" do
    out = build(failed_checks: [
      {
        name: "Backend CI",
        conclusion: "failure",
        html_url: "https://github.com/x/y/runs/1",
        summary: "Backend failed",
        target_context: {
          target_label: "//:backend",
          target_kind: "repo_check",
          project_id: "web",
          source_scope: [ "app/**/*.rb" ],
          dependencies: [ "//:shared" ],
          suggested_fixes: [
            "Add an explicit `deps:` edge to //:backend.",
            "Move the grader into the nested `.syrus.yml`."
          ]
        }
      }
    ]).to_s

    expect(out).to include("Target context:")
    expect(out).to include('"target_label": "//:backend"')
    expect(out).to include('"project_id": "web"')
    expect(out).to include("Add an explicit `deps:` edge to //:backend.")
    expect(out.index("Target context:")).to be < out.index("Structured error context:")
  end

  it "preserves false check values over conflicting string keys" do
    check = checks.first.merge(summary: false, "summary" => "stale summary")
    out = build(failed_checks: [ check ]).to_s

    expect(out).to include("GitHub summary:\nfalse")
    expect(out).not_to include("stale summary")
  end

  describe "injected_context" do
    it "is omitted when not provided" do
      out = build.to_s
      expect(out).not_to include("plugin-injected")
    end

    it "is omitted when all entries are nil" do
      out = build(injected_context: [ nil, nil ]).to_s
      expect(out).not_to include("plugin-injected")
    end

    it "includes injected text in the rendered output" do
      out = build(injected_context: [ "plugin-injected hint" ]).to_s
      expect(out).to include("plugin-injected hint")
    end

    it "joins multiple injected strings in registration order" do
      out = build(injected_context: [ "First injection", "Second injection" ]).to_s
      expect(out.index("First injection")).to be < out.index("Second injection")
    end
  end
end
