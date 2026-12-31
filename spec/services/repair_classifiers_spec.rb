require "rails_helper"

RSpec.describe RepairClassifiers do
  let_it_be(:repository) { Factories.repository(main_branch_health_enabled: true, last_health_checked_sha: "abc") }
  let_it_be(:workflow) do
    Factories.job_with_run(
      repository: repository, workflow_attrs: { state: "failed" }, run_attrs: { state: "failed" },
      step_attrs: {
        kind: "grader", state: "failed", details: {
          "name" => "rspec", "failures" => "allow_inherited", "base_retry" => { "strategy" => "plugin" },
          "base_retry_result" => { "ran" => true, "inherited" => true, "reason" => "same_failures" }
        }
      }
    ).workflows.sole
  end

  it "returns the main-health provider's classification through the generic point" do
    step = workflow.steps.sole
    result = described_class.classify(workflow:, failed_steps: [ step ])

    expect(result).to be_inherited
    expect(result.evidence).to include("sha" => "abc")
    expect(result.inherited_names).to eq([ "rspec" ])
    expect(result.new_names).to be_empty
    expect(result.classifications).to include(include("candidate_step_id" => step.id, "name" => "rspec", "inherited" => true))
  end

  it "has an absent result when no classifier claims the failure" do
    expect(described_class.classify(workflow:)).to be_nil
  end
end
