require "rails_helper"

# Exhaustive over the four booleans RunJob's ownership decision observes.
RSpec.describe "Execution ownership model conformance" do
  FormalConformance.cases("execution_ownership").each do |example|
    it "matches RunJob's owner consistency decision for #{example.except('consistent').inspect}" do
      creator_id = 1
      workflow_id = example.fetch("workflow_is_creator") ? creator_id : 2
      owner_id = if example.fetch("owner_present")
        example.fetch("workflow_is_owner") ? workflow_id : 3
      end
      run_id = example.fetch("run_matches_workflow") ? workflow_id : 4

      runner = RunJob.allocate
      runner.instance_variable_set(:@job, Struct.new(:user_id, :owner_user_id).new(creator_id, owner_id))
      runner.instance_variable_set(:@workflow, Struct.new(:user_id).new(workflow_id))
      runner.instance_variable_set(:@run, Struct.new(:user_id).new(run_id))
      actual = runner.send(:execution_owner_consistent?)

      expect(actual).to eq(example.fetch("consistent"))
    end
  end
end
