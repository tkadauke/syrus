require "rails_helper"

# Every Workflow failure carries a Problem (code, evidence, provenance) and
# every Step failed without a Run records a typed reason. Paths that already
# have a richer spec (terminal_workflow_sync, run_completion_reconciler,
# repair_executor, the dispatcher's barrier) assert the carrier there.
RSpec.describe "failure carrier" do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository) }
  let(:workflow) { Workflow.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago) }
  let(:step) { Step.create!(workflow: workflow, kind: "implement", position: 0, state: "running") }

  def failed_run(step:, outcome: nil, problem_code: nil)
    run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "failed", agent_outcome: outcome)
    RunDiagnostic.create!(run: run, error_class: "Steps::Base::StepFailed", error_message: "boom",
                          problem_code: problem_code, problem_provenance: ("structured" if problem_code)) if problem_code
    run
  end

  describe "Workflow#record_run_failure! (run failure limit)" do
    it "carries the last failed Run's problem code with the limit as evidence" do
      AppSetting.current.update!(max_job_failures: 1)
      run = failed_run(step: step, problem_code: "provider_transient")

      workflow.record_run_failure!

      expect(workflow.reload).to be_failed
      expect(workflow.problem).to have_attributes(code: "provider_transient", provenance: "structured")
      expect(workflow.problem.evidence).to include(run_id: run.id, failure_count: 1, max_job_failures: 1)
    end

    it "marks the carrier inferred when no Run explains the failure" do
      AppSetting.current.update!(max_job_failures: 1)

      workflow.record_run_failure!

      expect(workflow.reload.problem).to have_attributes(code: "application_error", provenance: "inferred")
    end
  end

  describe "StepDispatcher hard failures" do
    it "declares the reason the dispatcher chose, including terminal_descendant_failed_after_success" do
      StepDispatcher.new(workflow).send(:hard_fail_workflow!, "terminal_descendant_failed_after_success")

      expect(workflow.reload).to be_failed
      expect(workflow.problem).to have_attributes(code: "terminal_descendant_failed_after_success", scope: :workflow,
                                                  provenance: "structured")
    end

    it "carries the failed step's Run problem when no reason was given" do
      step.update_columns(state: "failed")
      failed_run(step: step, problem_code: "git_conflict")

      StepDispatcher.new(workflow, advancing_from: step).send(:hard_fail_workflow!)

      expect(workflow.reload.problem).to have_attributes(code: "git_conflict")
      expect(workflow.problem.evidence).to include(step_id: step.id)
    end

    it "declares the landing failure code of an unstartable landing workflow" do
      StepDispatcher.fail_in_flight_landing_workflow!(workflow, "no worker", failure_code: "worker_died")

      expect(workflow.reload).to be_failed
      expect(workflow.problem).to have_attributes(code: "worker_died", provenance: "structured")
    end

    it "falls back to the last failed Run when the landing failure code is not a Problem" do
      failed_run(step: step, problem_code: "timeout")

      StepDispatcher.fail_in_flight_landing_workflow!(workflow, "blocked", failure_code: "landing_start_blocked")

      expect(workflow.reload.problem).to have_attributes(code: "timeout")
    end
  end

  describe "a repository configuration Problem" do
    it "opens a repository issue when the base branch is the missing branch" do
      workflow.declare_problem(Problem[:base_branch_missing, evidence: { branch: repository.base_default_branch, repository: repository.slug }])
      workflow.fail!

      expect(RepositoryConfigIssue.open_issues.where(repository_id: repository.id, kind: "base_branch_missing")).to exist
    end

    it "opens nothing for a missing job branch or any other Problem" do
      workflow.declare_problem(Problem[:base_branch_missing, evidence: { branch: "syrus/issue-9", repository: repository.slug }])
      workflow.fail!

      expect(RepositoryConfigIssue.where(repository_id: repository.id)).to be_empty
    end
  end

  describe "the fail event backstop" do
    it "types a Workflow whose fail site declared nothing, marked inferred" do
      workflow.fail!

      expect(workflow.reload.problem).to have_attributes(code: "application_error", provenance: "inferred")
      expect(workflow.problem.evidence).to include(undeclared_fail_site: true)
    end

    it "keeps a carrier the site declared" do
      workflow.declare_problem(Problem[:workspace_lost])
      workflow.fail!

      expect(workflow.reload.problem.code).to eq("workspace_lost")
    end

    it "does not backfill rows written before the carrier existed" do
      expect(Workflow.new.problem).to be_nil
    end
  end

  describe "Steps failed without a Run" do
    it "records a typed reason when failed behind an unstarted retry" do
      prior = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "queued")
      failed_run(step: prior, problem_code: "timeout")
      unstarted = Run.create!(job: job, step: prior, trigger_kind: "initial", state: "cancelled")

      workflow.send(:restore_failure_behind_unstarted_retry!, unstarted)

      expect(prior.reload).to be_failed
      expect(prior.failure_problem).to have_attributes(code: "timeout", provenance: "structured")
      expect(prior.failure_problem.evidence).to include(reason: "failure_behind_unstarted_retry")
    end

    it "records a typed reason when a step failed Run-less is backstopped" do
      step.fail!

      expect(step.reload.failure_problem).to have_attributes(code: "application_error", provenance: "inferred")
    end

    it "does not backstop a step whose failed Run explains it" do
      failed_run(step: step, problem_code: "timeout")
      step.fail!

      expect(step.reload.failure_problem).to be_nil
    end

    it "records the worker_died problem for a step abandoned by a dead worker" do
      step.declare_failure_problem(Problem[:worker_died, evidence: { run_id: 1 }])
      step.fail!

      expect(step.reload.failure_problem).to have_attributes(code: "worker_died", provenance: "structured")
    end

    it "records the problem of the Run a step is synchronized from" do
      run = failed_run(step: step, problem_code: "agent_max_turns")

      Steps::StateSynchronizer.from_latest_terminal_run!(step, runs: [ run ])

      expect(step.reload).to be_failed
      expect(step.failure_problem).to have_attributes(code: "agent_max_turns")
    end
  end

  describe "Problem.from_run" do
    it "falls back to the agent_outcome when the diagnostic declared nothing" do
      run = failed_run(step: step, outcome: "worker_died")

      expect(Problem.from_run(run)).to have_attributes(code: "worker_died", provenance: "structured")
    end

    it "is inferred application_error with nothing to go on" do
      expect(Problem.from_run(nil)).to have_attributes(code: "application_error", provenance: "inferred")
    end
  end
end
