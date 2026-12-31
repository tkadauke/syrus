require "rails_helper"

# The fixture exhausts pairs of the five child states distinguished by the
# model and invokes the real AASM transitions and helper methods. Lean proves
# the properties for arbitrary finite child sets; two children keep this
# stateful ActiveRecord conformance check focused and fast.
RSpec.describe "EpicTransitions model conformance" do
  cases = FormalConformance.cases("epic_transitions")
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  STARTED_RUN_STATES = %w[running succeeded failed].freeze

  def child_for(epic, abstract_state, number, started_run_state: nil)
    if abstract_state == "started" && started_run_state
      return Factories.job_with_run(
        user: user,
        repository: repository,
        epic: epic,
        issue_number: number,
        state: "queued",
        run_attrs: { state: started_run_state }
      )
    end

    attributes = case abstract_state
    when "held" then { state: "blocked_by_epic" }
    when "queued_unstarted" then { state: "queued" }
    when "started" then { state: "running" }
    when "closed_success" then { state: "closed", closure_reason: "pr_merged" }
    when "closed_failure" then { state: "closed", closure_reason: "cancelled" }
    else raise "unknown fixture child state: #{abstract_state}"
    end
    Factories.job_record(
      user: user, repository: repository, epic: epic, issue_number: number, **attributes
    )
  end

  def abstract_child_state(job)
    return job.normalized_closure_reason.in?(Epic::SUCCESSFUL_JOB_CLOSURE_REASONS) ? "closed_success" : "closed_failure" if job.closed?
    return "held" if job.blocked_by_epic?
    if job.queued?
      return "started" if job.runs.where(state: STARTED_RUN_STATES).exists?

      return "queued_unstarted"
    end

    "started"
  end

  conformance_cases = cases.flat_map do |example|
    variants = example.fetch("children").map do |child|
      child == "started" && example.fetch("action") == "unstart" ? STARTED_RUN_STATES : [ nil ]
    end
    variants.first.product(*variants.drop(1)).map { |started_run_states| [ example, started_run_states ] }
  end

  it "covers every pair of child states and both auto-complete actor permissions" do
    states = %w[held queued_unstarted started closed_success closed_failure]
    expect_input_coverage(cases, flags: %w[actor_allowed], children: states.repeated_permutation(2).to_a,
      action: %w[complete auto_complete archive unstart]) do |input|
      input.fetch("action") == "auto_complete" || input.fetch("actor_allowed")
    end
    expect(conformance_cases.flat_map(&:last).compact.uniq).to contain_exactly(*STARTED_RUN_STATES)
  end

  conformance_cases.each_with_index do |(example, started_run_states), case_index|
    action, children, actor_allowed = example.values_at("action", "children", "actor_allowed")

    it "matches #{action} for #{children.join(', ')} with runs=#{started_run_states.compact.join(', ')} and actor_allowed=#{actor_allowed}" do
      # Creating a sibling refreshes an in-progress Epic and can release an
      # earlier held child. Assemble the modeled inputs before enabling that behavior.
      epic = Factories.epic(user: user, repository: repository, state: "ready")
      jobs = children.each_with_index.map do |child_state, child_index|
        child_for(
          epic,
          child_state,
          10_000 + case_index * 2 + child_index,
          started_run_state: started_run_states.fetch(child_index)
        )
      end

      epic.update!(state: "in_progress") unless action == "archive"
      expect(jobs.map { |job| abstract_child_state(job.reload) }).to eq(children)
      allow(epic).to receive(:actor_can_advance?).and_return(actor_allowed)

      actual_complete = epic.complete?
      case action
      when "complete" then nil
      when "auto_complete" then epic.auto_complete!
      when "archive" then epic.archive!
      when "unstart" then epic.unstart!
      end

      expect(actual_complete).to eq(example.fetch("is_complete"))
      expect(epic.reload.state).to eq(example.fetch("epic_state"))
      expect(jobs.map { |job| abstract_child_state(job.reload) }).to eq(example.fetch("children_after"))
    end
  end
end
