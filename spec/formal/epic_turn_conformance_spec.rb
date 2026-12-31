require "rails_helper"
require "json"

# Conformance (formal/INTEGRATION.md, layer 3): formal/fixtures/epic_turn.json
# is EpicTurn.mayStartW for a linear Epic of three children, every state of each
# child's implementation Workflow, every chain of Job dependencies a linear Epic
# admits (13, from none to a full chain) and every queued candidate, generated
# by `lake exe syrus_oracle fixture epic_turn`. This builds the same Epic with
# the same unsatisfied JobDependency rows and runs the real
# StepDispatcher.epic_sibling_blocking?, which must block exactly when the model
# says the candidate may not start, including the turn skip of a child waiting
# on a queued sibling.
RSpec.describe "EpicTurn model conformance" do
  cases = FormalConformance.cases("epic_turn")
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:epic) { Factories.epic(user: user, repository: repository, epic_dependency_policy: "linear") }

  it "covers every state of three children, every admitted chain and every queued candidate" do
    children = [ 0, 1, 2 ]
    chains = (1..3).flat_map do |length|
      children.permutation(length).map do |order|
        dependencies = Array.new(children.size)
        order.each_cons(2) { |parent, child| dependencies[child] = parent }
        dependencies
      end
    end
    states = %w[queued running failed succeeded].repeated_permutation(children.size).to_a
    expect_input_coverage(cases, states:, waits_on: chains.uniq, candidate: children) do |row|
      row.fetch("states").fetch(row.fetch("candidate")) == "queued"
    end
  end

  cases.group_by { |row| row.fetch("waits_on") }.each do |waits_on, rows|
    it "checks every queued candidate with dependencies #{waits_on.inspect}" do
      created = Time.zone.parse("2026-11-23 10:00:00")
      jobs = waits_on.each_index.map do |index|
        Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 100 + index)
      end
      # Unsatisfied: the upstream Job is still queued, neither approved nor done.
      waits_on.each_with_index do |upstream, index|
        JobDependency.create!(job: jobs[index], depends_on_job: jobs[upstream], source: "manual") if upstream
      end
      workflows = jobs.each_with_index.map do |job, index|
        Workflow.create!(job:, trigger_kind: "initial", state: "queued", created_at: created + index.minutes)
      end

      rows.each do |row|
        workflows.zip(row.fetch("states")).each { |workflow, state| workflow.update_columns(state:) }
        candidate = workflows.fetch(row.fetch("candidate"))
        expect(StepDispatcher.epic_sibling_blocking?(candidate.reload)).to eq(!row.fetch("may_start")),
          "Wrong sibling blocking decision for #{row.inspect}"
      end
    end
  end
end
