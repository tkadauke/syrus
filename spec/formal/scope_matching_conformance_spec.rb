require "rails_helper"

RSpec.describe "ScopeMatching model conformance" do
  cases = FormalConformance.cases("scope_matching")

  it "matches the real policy decision across workflow and repository role selectors" do
    expect(cases.size).to eq(96)
    cases.each do |row|
      role = row.fetch("registered") ? AgentRole::WORKFLOW_IMPLEMENT : AgentRole::CHAT_PLANNER
      other = AgentRole::WORKFLOW_MANUAL
      types = %w[repository_role workflow_role]
      types.reverse! unless row.fetch("repository_rule")
      selectors = {
        subject_selector_type: types.first,
        subject_selector_id: row.fetch("expected_matches") ? role : other,
        subject_repository_id: row.fetch("binding").nonzero?
      }.compact
      context = {
        role:, subject_selector_type: types.last,
        subject_selector_id: row.fetch("actual_matches") ? role : other,
        subject_repository_id: (1 if row.fetch("context_repo"))
      }.compact
      rule = Permissions::PolicyRule.new(id: "role", layer: :agent, policy: :deny, source: "operator", selectors:)
      invocation = Permissions::PolicyEvaluator::Invocation.new(
        capability: "records.read@v1", operation: "records.read/list@v1",
        effects: [ :local_read ], risk: :low, resource_scope: {}, classification: nil
      )
      expect(rule.matches?(invocation, descriptor: nil, context:)).to eq(row.fetch("matches_rule")), row.inspect
    end
  end
end
