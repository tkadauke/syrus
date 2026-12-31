require "rails_helper"
require "webmock/rspec"

RSpec.describe "CI read tools" do
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "running", pr_number: 42, branch_name: "syrus/issue-42") }
  let(:workflow) { Workflows::Initial.instantiate(job: job) }
  let(:run) { workflow.first_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind) }
  let(:api) { "https://api.github.com/repos/acme/widgets" }
  let(:checks) do
    [
      { name: "e2e", status: "completed", conclusion: "failure", output: { summary: "Process completed with exit code 1." },
        html_url: "https://github.com/acme/widgets/actions/runs/9/job/77" },
      { name: "lint", status: "completed", conclusion: "success", html_url: "https://github.com/acme/widgets/runs/5" },
      { name: "codecov", status: "completed", conclusion: "failure", html_url: "https://codecov.io/x",
        output: { text: "coverage dropped by 3%" } }
    ]
  end

  before do
    headers = { "Content-Type" => "application/json" }
    stub_request(:get, "#{api}/pulls/42").to_return(headers:, body: { head: { sha: "a" * 40 } }.to_json)
    stub_request(:get, "#{api}/commits/#{"a" * 40}/check-runs").with(query: hash_including({})).to_return(headers:, body: { check_runs: checks }.to_json)
  end

  def payload(response) = JSON.parse(response.content.first[:text])

  describe Mcp::Tools::ListCiChecksTool do
    it "lists the checks on the Job's pull request head and says which logs are readable" do
      response = described_class.call(server_context: { run: run })

      expect(response).not_to be_error
      body = payload(response)
      expect(body).to include("pr_number" => 42, "head_sha" => "a" * 40)
      expect(body["checks"].map { |check| [ check["name"], check["log_available"] ] }).to eq(
        [ [ "e2e", true ], [ "lint", false ], [ "codecov", true ] ]
      )
    end

    it "refuses outside a workflow run" do
      response = described_class.call(server_context: {})

      expect(response).to be_error
    end

    it "explains when the Job has no pull request yet" do
      job.update_columns(pr_number: nil)

      response = described_class.call(server_context: { run: run })

      expect(response).to be_error
      expect(response.content.first[:text]).to include("has no pull request yet")
    end
  end

  describe Mcp::Tools::ReadCiLogTool do
    let(:log) { (1..500).map { |i| "line #{i}" }.join("\n") + "\nFailure: expected token ghp_abcdefghijklmnopqrstuvwxyz0123456789 to work\nline 502" }

    before { stub_request(:get, "#{api}/actions/jobs/77/logs").to_return(body: log) }

    it "returns the tail of an Actions job log with secrets redacted" do
      response = described_class.call(check_name: "e2e", tail_lines: 3, server_context: { run: run })

      expect(response).not_to be_error
      body = payload(response)
      expect(body).to include("source" => "actions_job_log", "total_lines" => 502, "returned_lines" => 3, "truncated" => true)
      expect(body["log"]).to start_with("line 500")
      expect(body["log"]).not_to include("ghp_abcdefghijklmnopqrstuvwxyz0123456789")
    end

    it "returns only matching lines with context" do
      body = payload(described_class.call(check_name: "e2e", match: "FAILURE:", server_context: { run: run }))

      expect(body["log"].lines.map(&:chomp)).to eq([
        "line 498", "line 499", "line 500", "Failure: expected token [redacted] to work", "line 502"
      ])
    end

    it "falls back to the check's own output for a non-Actions check" do
      body = payload(described_class.call(check_name: "codecov", server_context: { run: run }))

      expect(body).to include("source" => "check_output", "log" => "coverage dropped by 3%")
    end

    it "names the available checks when the requested one does not exist" do
      response = described_class.call(check_name: "rspec", server_context: { run: run })

      expect(response).to be_error
      expect(response.content.first[:text]).to include("e2e, lint, codecov")
    end

    it "says plainly when GitHub has no log left to read" do
      stub_request(:get, "#{api}/actions/jobs/77/logs").to_return(status: 404)

      response = described_class.call(check_name: "e2e", server_context: { run: run })

      expect(response).to be_error
      expect(response.content.first[:text]).to include("no readable log")
    end
  end
end
