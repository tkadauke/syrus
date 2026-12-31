require "rails_helper"

# workflow-engine-v3 A3 and A5: the dispatcher names no specific step kind.
#
# It used to carry one hardcoded copy of the reviewer-loop exit logic per
# reviewer -- same method, three constants swapped, so a third reviewer cost a
# third copy -- and it named "grader" directly when matching a loop against its
# template, because GraderFanout inserts Steps the template does not describe.
# Both are declarations on Step::Kind now.
RSpec.describe "StepDispatcher names no specific step kind" do
  it "declares a review gate on every reviewer step kind" do
    core_review_gate_kinds = Step::Kind.review_gate_kinds - Workflows::CompositionAnchors.judges(
      job: Factories.job, trigger_kind: "initial", agent_step: "implement"
    ).flat_map(&:steps)

    expect(Step::Kind.review_gate_kinds).to match_array(Step::Kind.entries.select(&:review_gate).map(&:kind))
    expect(core_review_gate_kinds).to include("adversarial_review", "security_review")
  end

  it "declares the artifact, exit verdicts and cancellation reason for each" do
    Step::Kind.review_gate_kinds.each do |kind|
      gate = Step::Kind.review_gate_for(kind)

      expect(gate[:artifact_key]).to be_present, "#{kind} declares no artifact_key"
      expect(gate[:exit_verdicts]).to be_present, "#{kind} declares no exit_verdicts"
      expect(gate[:cancellation_reason]).to be_present, "#{kind} declares no cancellation_reason"
    end
  end

  # "skipped" means the reviewer could not produce an actionable review, which
  # exits the loop the same way "approved" does -- there is nothing for another
  # iteration to address.
  it "lets reviewer steps exit on skipped as well as approved" do
    expect(Step::Kind.review_gate_for("adversarial_review")[:exit_verdicts]).to contain_exactly("approved", "skipped")
    expect(Step::Kind.review_gate_for("security_review")[:exit_verdicts]).to contain_exactly("approved", "skipped")
  end

  it "returns no gate for a step kind that is not a reviewer" do
    expect(Step::Kind.review_gate_for("implement")).to be_nil
    expect(Step::Kind.review_gate_for("not_a_step_kind")).to be_nil
  end

  it "does not name a reviewer step kind anywhere in StepDispatcher" do
    source = Rails.root.join("app/services/step_dispatcher.rb").read
    code = source.lines.reject { |line| line.strip.start_with?("#") }.join

    Step::Kind.review_gate_kinds.each do |kind|
      expect(code).not_to include(kind), "StepDispatcher still names #{kind}"
    end
  end

  # A5's half: the dispatcher used to name "grader" directly, because
  # Steps::GraderFanout inserts Steps the template does not describe. Which
  # kinds those are is declared now, so a second fan-out step kind is a
  # registry entry rather than another name in the dispatcher.
  it "declares which step kinds are inserted at run time" do
    expect(Step::Kind.runtime_inserted_kinds).to match_array(Step::Kind.entries.select(&:runtime_inserted).map(&:kind))
    expect(Step::Kind.runtime_inserted_kinds).to include("grader", "merge_train_multisect_evaluate", "review_panel_collect")
  end

  it "does not name a runtime-inserted step kind anywhere in StepDispatcher" do
    source = Rails.root.join("app/services/step_dispatcher.rb").read
    code = source.lines.reject { |line| line.strip.start_with?("#") }.join

    Step::Kind.runtime_inserted_kinds.each do |kind|
      expect(code).not_to include(%("#{kind}")), "StepDispatcher still names #{kind}"
    end
  end
end
