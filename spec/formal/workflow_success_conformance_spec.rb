require "rails_helper"

# Conformance for WorkflowSuccess. The fixture exhausts lists of zero, one and
# two representative Steps. The Lean theorem itself is polymorphic in list
# length; this fixture binds each reduced fact to the real Ruby policy registry
# and methods, and separately drives every publication short-circuit.
RSpec.describe "WorkflowSuccess model conformance", :ci_only do
  cases = FormalConformance.cases("workflow_success")

  let(:job) { Factories.job }

  def create_steps(workflow, modeled_steps)
    modeled_steps.each_with_index do |modeled, index|
      kind = if modeled.fetch("barrier")
        "grader_collect"
      elsif modeled.fetch("advances_on_failure")
        "grader"
      else
        "implement"
      end
      state = modeled.fetch("state") == "other" ? "blocked" : modeled.fetch("state")
      details = {}
      details[Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY] = true if modeled.fetch("barrier_superseded")
      if modeled.fetch("terminal_superseded") && !modeled.fetch("barrier_superseded")
        details["superseded_by_manual_grade_loop_restart"] = true
      end
      details["try_branch_expanded"] = true if modeled.fetch("handled_by_try_branch")
      Step.create!(workflow: workflow, kind: kind, state: state, position: index,
        loop_id: modeled.fetch("barrier") ? "loop-#{index}" : nil, details: details)
    end
  end

  def publication_missing(publication)
    publication_job = Factories.job
    trigger_kind = publication == "preflight" ? "main_branch_repair" : "initial"
    workflow = Workflow.create!(job: publication_job, trigger_kind: trigger_kind, state: "running")
    kinds = publication == "no_kinds" ? [] : [ "pr_open" ]
    allow(workflow).to receive(:work_definition).and_return(instance_double(WorkDefinitions::Base,
      review_publication_step_kinds: kinds))

    unless publication.in?([ "no_kinds", "no_step" ])
      state = publication == "succeeded" ? "succeeded" : "failed"
      Step.create!(workflow: workflow, kind: "pr_open", state: state, position: 0)
    end
    allow(workflow).to receive(:own_job_closure_pending?).and_return(publication == "own_closure")
    publication_job.update_columns(pr_number: 123) if publication == "existing_pr"
    allow(publication_job).to receive(:infrastructure_job?).and_return(publication == "infrastructure")
    workflow.set_artifact!("preflight_passed", true) if publication == "preflight"

    workflow.pr_publication_missing_after_success?
  end

  def finish_action(workflow, live_descendants, may_succeed, publication_missing)
    dispatcher = StepDispatcher.new(workflow)
    action = "unchanged"
    allow(dispatcher).to receive(:workflow_finish_blocked_by_live_descendants?).and_return(live_descendants)
    allow(dispatcher).to receive(:hard_fail_workflow!) { action = "hard_fail" }
    allow(dispatcher).to receive(:fail_for_cancelled_tail!) { action = "hard_fail" }
    allow(dispatcher).to receive(:pushed_workflow?).and_return(false)
    allow(dispatcher).to receive(:schedule_mergeability_recheck)
    allow(dispatcher).to receive(:schedule_auto_merge_recheck)
    allow(workflow).to receive(:pr_publication_missing_after_success?).and_return(publication_missing)
    allow(workflow).to receive(:may_succeed?).and_return(may_succeed)
    allow(workflow).to receive(:succeed!) { action = "succeed" }
    allow(workflow).to receive(:save!)

    dispatcher.send(:finish_workflow!)
    live_descendants ? "wait" : action
  end

  it "covers every reduced Step list and publication short-circuit" do
    expect(cases.size).to eq(122)
    expect(cases).to include(include("steps" => include(include(
      "barrier" => true,
      "barrier_superseded" => false,
      "terminal_superseded" => true
    ))))
    expect(cases).to include(include("steps" => include(include(
      "handled_by_try_branch" => true,
      "state" => "failed"
    ))))
    expect(cases).to include(include("steps" => include(include(
      "advances_on_failure" => true,
      "state" => "skipped"
    ))))
    expect(cases.map { |example| example.fetch("publication") }.uniq).to contain_exactly(
      "no_kinds", "no_step", "succeeded", "own_closure", "existing_pr", "infrastructure", "preflight", "missing"
    )
  end

  cases.each_with_index do |example, number|
    it "case #{number}: matches the workflow outcome decisions" do
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      create_steps(workflow, example.fetch("steps"))

      expect(workflow.uncleared_retry_until_barrier?).to eq(example.fetch("uncleared_barrier"))
      expect(workflow.terminal_descendant_outcome&.to_s || "unfinished").to eq(example.fetch("terminal_outcome"))
      expect(publication_missing(example.fetch("publication"))).to eq(example.fetch("publication_missing"))
      expect(finish_action(workflow, example.fetch("live_descendants"), example.fetch("may_succeed"),
        example.fetch("publication_missing")))
        .to eq(example.fetch("finish"))
    end
  end
end
