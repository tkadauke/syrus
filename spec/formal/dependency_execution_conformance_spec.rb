require "rails_helper"

RSpec.describe "Open Job dependency conformance" do
  it "matches Lean on execution readiness and strict success outside a shared Epic" do
    repository = Factories.repository
    other = Factories.repository(user: repository.user)
    parent = Factories.job_record(repository:, issue_number: 10, branch_name: "syrus/parent", pr_number: 10)
    run = parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider)
    child = Factories.job_record(repository:, issue_number: 11)

    FormalConformance.cases("dependency_execution").each do |row|
      child.repository = row.fetch("same_repository") ? repository : other
      parent.state = row.fetch("state")
      parent.approval_withdrawn_at = row.fetch("withdrawn") ? Time.current : nil
      run.update_column(:head_sha, row.fetch("pr_ready") ? "a" * 40 : nil)
      parent.runs.reset
      edge = JobDependency.new(job: child, depends_on_job: parent, satisfaction_mode: "success")

      aggregate_failures(row.inspect) do
        expect(edge.execution_dependency_satisfied?).to eq(row.fetch("executable"))
        expect(edge.dependency_succeeded?).to eq(row.fetch("strict"))
      end
    end
  end
end
