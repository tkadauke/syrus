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
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:epic) { Factories.epic(user: user, repository: repository, epic_dependency_policy: "linear") }

  it "covers every state of three children, every admitted chain and every queued candidate" do
    expect(cases.size).to eq(624)
    expect(cases.map { |c| c.fetch("waits_on") }.uniq.size).to eq(13)
  end

  cases.each do |example|
    states, waits_on, candidate, may_start = example.values_at("states", "waits_on", "candidate", "may_start")
    chain = waits_on.each_with_index.filter_map { |upstream, index| "#{index}->#{upstream}" if upstream }

    it "#{may_start ? 'lets' : 'stops'} child #{candidate} start when the children are #{states.join(', ')}#{" waiting #{chain.join(' ')}" if chain.any?}" do
      created = Time.zone.parse("2026-11-23 10:00:00")
      jobs = states.each_index.map do |index|
        Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 100 + index)
      end
      # Unsatisfied: the upstream Job is still queued, neither approved nor done.
      waits_on.each_with_index do |upstream, index|
        JobDependency.create!(job: jobs[index], depends_on_job: jobs[upstream], source: "manual") if upstream
      end
      workflows = states.each_with_index.map do |state, index|
        Workflow.create!(job: jobs[index], trigger_kind: "initial", state: state, created_at: created + index.minutes)
      end

      expect(StepDispatcher.epic_sibling_blocking?(workflows.fetch(candidate))).to eq(!may_start)
    end
  end
end
