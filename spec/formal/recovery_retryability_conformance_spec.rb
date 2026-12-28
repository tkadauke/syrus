require "rails_helper"

# Every registered Step handler is paired with every canonical Problem code.
# The Lean fixture answers the declaration invariant for the resulting action,
# automatic flag, and Problem retryability.
RSpec.describe "Recovery retryability model conformance" do
  RETRY_ACTIONS = %i[retry_step rerun_iteration restart_grade_loop].freeze

  cases = FormalConformance.cases("recovery_retryability").index_by do |row|
    row.slice("action", "automatic", "retryable")
  end

  def model_action(action)
    action.to_s.in?(%w[retry_step rerun_iteration restart_grade_loop branch]) ? action.to_s : "other"
  end

  it "matches every registered Step class against every Problem code" do
    Step::Kind.entries.each do |entry|
      Problem::Kind.entries.each do |problem|
        declaration = entry.handler_class.recovery_for(problem.code)
        next if declaration.equal?(Steps::Base::UNDECLARED)

        input = {
          "action" => model_action(declaration.with),
          "automatic" => declaration.automatic,
          "retryable" => problem.retryable
        }
        expected = cases.fetch(input)

        aggregate_failures "#{entry.kind} / #{problem.code}" do
          expect(expected.fetch("retry_action")).to eq(RETRY_ACTIONS.include?(declaration.with))
          expect(expected.fetch("valid")).to be(true),
            "unsafe automatic recovery for #{entry.kind} / #{problem.code}: #{input.inspect}"
        end
      end
    end
  end

  it "lists every automatic non-retryable declaration as the branch exception" do
    exceptions = Step::Kind.entries.product(Problem::Kind.entries).filter_map do |entry, problem|
      declaration = entry.handler_class.recovery_for(problem.code)
      next if declaration.equal?(Steps::Base::UNDECLARED) || !declaration.automatic || problem.retryable

      [entry.kind, problem.code, declaration.with]
    end

    expect(exceptions).to contain_exactly(
      ["unland_revert", "landing_base_moved_regrade", :branch],
      ["pr_open", "branch_diverged", :branch],
      ["pr_open", "landing_base_moved_regrade", :branch],
      ["push", "landing_base_moved_regrade", :branch],
      ["push_agent_rebase", "landing_base_moved_regrade", :branch],
      ["push_after_rebase", "landing_base_moved_regrade", :branch],
      ["stack_base_agent_rebase", "landing_base_moved_regrade", :branch],
      ["auto_rebase", "landing_base_moved_regrade", :branch],
      ["base_refresh_rebase", "landing_base_moved_regrade", :branch],
      ["agent_rebase", "landing_base_moved_regrade", :branch],
      ["force_push", "landing_base_moved_regrade", :branch],
      ["promotion_publish", "landing_base_moved_regrade", :branch],
      ["hotfix_sync_publish", "landing_base_moved_regrade", :branch],
      ["upstream_export_publish", "landing_base_moved_regrade", :branch],
      ["stack_auto_rebase", "landing_base_moved_regrade", :branch],
      ["stack_agent_rebase", "landing_base_moved_regrade", :branch],
      ["stack_force_push", "landing_base_moved_regrade", :branch],
      ["mergeability_preflight", "landing_base_moved_regrade", :branch],
      ["auto_merge", "landing_base_moved_regrade", :branch],
      ["external_pr_merge", "landing_base_moved_regrade", :branch],
      ["merge_train_agent_rebase", "landing_base_moved_regrade", :branch],
      ["auto_close", "landing_base_moved_regrade", :branch]
    )
  end
end
