require "rails_helper"

# Reconciler: every automatic repair action has an executor, and every
# executor is reachable from a plan.
#
# RepairExecutor looks a plan's action up by policy class name and falls back
# to Policies::Default, which only records "no executor policy exists". An
# automatic plan whose action has no policy would therefore be planned,
# skipped and re-planned on every pass without ever repairing anything. The
# other direction is dead code that still carries authority: a policy no
# planner emits keeps its effect (failing landing workflows, cancelling work)
# callable for whatever next names it. RepairPlanner names every action as a
# literal, so the source is the inventory.
RSpec.describe "WorkEngine repair actions" do
  def planner_source = File.read(Rails.root.join("app/services/work_engine/repair_planner.rb"))

  let(:automatic_calls) do
    parsed = Prism.parse(planner_source)
    expect(parsed.errors).to be_empty
    calls = []
    queue = [ parsed.value ]
    until queue.empty?
      node = queue.pop
      queue.concat(node.compact_child_nodes)
      calls << node if node.is_a?(Prism::CallNode) && node.name == :automatic_plan
    end
    calls
  end

  def literal_action(call)
    action = call.arguments&.arguments&.first
    action.unescaped if action.is_a?(Prism::StringNode) || action.is_a?(Prism::SymbolNode)
  end

  def planned
    automatic_calls.filter_map { |call| literal_action(call) }.uniq
  end

  def policies
    WorkEngine::RepairExecutor::Policies::Base.registry.keys - [ "default" ]
  end

  it "plans every automatic action with a literal name" do
    dynamic = automatic_calls.reject { |call| literal_action(call) }.map { |call| call.location.start_line }
    expect(dynamic).to be_empty, "Use literal automatic actions in repair_planner.rb at lines #{dynamic.join(', ')}"
  end

  it "has an executor policy for every automatic action" do
    expect(planned - policies).to be_empty
  end

  it "plans every executor policy automatically somewhere" do
    expect(policies - planned).to be_empty
  end

  it "falls back to an operator plan, never an automatic one, for an issue kind with no planner policy" do
    # Flagged safe to auto-repair: a missing policy must still not make it automatic.
    issue = WorkEngine::Reconciler::Issue.new(
      kind: "no_such_issue_kind", severity: "warning", evidence: {}, affected_ids: {},
      safe_to_auto_repair: true, recommended_repair_action: "no_such_action", explanation: "spec"
    )
    policy = WorkEngine::RepairPlanner::Policies::Base.for(issue.kind)
    plan = policy.new(issue: issue, result: nil, now: Time.current).plan

    expect(plan.auto_executable).to be(false)
    expect(plan.action).to eq("operator_review_recovery")
  end
end
