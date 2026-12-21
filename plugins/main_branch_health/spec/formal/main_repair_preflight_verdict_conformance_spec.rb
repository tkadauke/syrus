require "rails_helper"
require "tmpdir"

# The fixture covers the collector decision, its retry budget boundary, and
# the completion hook's HEAD binding. Each case executes the real Ruby methods.
RSpec.describe "Main repair PreflightVerdict model conformance" do
  cases = FormalConformance.cases("main_repair_preflight_verdict")

  cases.each do |example|
    required, status, attempt, source_evidence, current, expected_verdict, expected_healthy =
      example.values_at("required", "status", "attempt", "source_evidence", "evidence_current", "verdict", "healthy")

    it "answers #{expected_verdict} for required=#{required}, status=#{status}, attempt=#{attempt}, source_evidence=#{source_evidence}, current=#{current}" do
      user = Factories.user
      repository = Factories.repository(user:, main_branch_health_enabled: true, main_branch_repair_enabled: true)
      job = Job.create!(user:, repository:, kind: "direct", system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
                        issue_title: Job::MAIN_BRANCH_REPAIR_TITLE, issue_number: nil)
      workflow = Workflow.create!(job:, trigger_kind: "main_branch_repair", state: "running")
      collect = Step.create!(workflow:, kind: "preflight_grader_collect", position: 2, iteration: 1)
      details = { "name" => "required-ci", "required" => required, "infrastructure_retry_attempt" => attempt }
      step_state = status == "succeeded" ? "succeeded" : status == "skipped" ? "skipped" : "failed"
      details.merge!("exit_code" => 1, "output" => "1 failure") if status == "test_failed"
      details.merge!("outcome" => "infrastructure_failed", "outcome_reason" => "worker_died") if status == "infrastructure_failed"
      grader = Step.create!(workflow:, kind: "preflight_grader", position: 1, iteration: 1, state: step_state, details:)
      run = collect.runs.create!(job:, trigger_kind: workflow.trigger_kind, state: "running", iteration: 1)

      Dir.mktmpdir("preflight-verdict") do |dir|
        system("git", "init", "-q", dir, exception: true)
        system("git", "-C", dir, "config", "user.email", "test@example.com", exception: true)
        system("git", "-C", dir, "config", "user.name", "Test", exception: true)
        File.write(File.join(dir, "source.rb"), "source\n")
        system("git", "-C", dir, "add", "source.rb", exception: true)
        system("git", "-C", dir, "commit", "-qm", "source", exception: true)
        sha = `git -C #{Shellwords.escape(dir)} rev-parse HEAD`.strip
        grader.update!(details: grader.details.merge("source_sha" => sha)) unless source_evidence == "missing"
        if source_evidence == "disagreeing"
          Step.create!(
            workflow:, kind: "preflight_grader", position: 1, iteration: 1, state: step_state,
            details: details.merge("name" => "required-ci-2", "source_sha" => "different-head")
          )
        end
        repository.update!(grader_health: "broken", ci_health: "broken",
                           last_health_checked_sha: current ? sha : "newer-head")
        handler = Steps::PreflightGraderCollect.new(run)
        allow(handler).to receive(:workspace).and_return(instance_double(WorkflowWorkspace, path: Pathname.new(dir)))
        handler.call

        verdict = if workflow.reload.artifact("preflight_passed")
          "pass"
        elsif workflow.artifact("preflight_inconclusive")
          "inconclusive"
        elsif workflow.steps.where(kind: "preflight_grader", state: "queued").exists?
          "retry"
        else
          "repair"
        end
        expect(verdict).to eq(expected_verdict)

        allow(MainHealthChangedService).to receive(:on_health_change!)
        Workflows::MainBranchRepair.after_success(workflow)
        expect(repository.reload.main_health == "healthy").to eq(expected_healthy)
      end
    end
  end
end
