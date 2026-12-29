require "rails_helper"

RSpec.describe "Repair scope conformance" do
  it "isolates bundle histories from Epic train outcomes sharing their trigger" do
    cases = FormalConformance.cases("repair_scope")
    expect(cases.size).to eq(64)
    repository = Factories.repository
    expected = cases.each_with_index.to_h do |example, index|
      job = Factories.job_record(repository:, user: repository.user, issue_number: index + 1, state: "approved")
      example.fetch("events").each do |event|
        # The low bit records success. The high bit selects an Epic train
        # without a WorkUnit, exercising the historical trigger fallback.
        workflow = Workflow.create!(job:, trigger_kind: "merge_train",
          state: event.odd? ? "succeeded" : "failed",
          problem_code: ("required_commit_unavailable" if event.even?))
        attach_work_unit(workflow, kind: "job_bundle").work_unit_locks.active.each(&:release!) if event < 2
      end
      [ job.id, example.fetch("exhausted") ]
    end
    actual = WorkEngine::RelaunchCircuit.open_job_ids(expected.keys, definition: "job_bundle")
    expect(actual).to eq(expected.select { |_, exhausted| exhausted }.keys.to_set)
  end
end
