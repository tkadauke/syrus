require "rails_helper"

# formal/fixtures/smart_decision.json exhausts the documented finite domain.
# This spec invokes the three real private methods that decide whether each
# breadth/duration pair reaches SmartDecision#eligible. Catalog preview safety
# is an input because RuleDraft owns that separate decision.
RSpec.describe "SmartDecision model conformance" do
  cases = FormalConformance.cases("smart_decision")

  Request = Data.define(:action, :runtime_role, :origin_type, :chat_session_id, :payload)
  Item = Data.define(:resource_scope, :requested_durations)
  Preview = Data.define(:draft)

  def decision_for(input)
    request = Request.new(
      action: input.fetch("permission_action") ? Permissions::PermissionRequest::ACTION : "authorized_tool_call",
      runtime_role: input.fetch("coworker_role") ? AgentRole::COWORKER : AgentRole::CHAT_PLANNER,
      origin_type: input.fetch("origin_job") ? "Job" : "ChatSession",
      chat_session_id: input.fetch("chat_present") ? 1 : nil,
      payload: { "requested_duration" => input.fetch("request_maximum") }
    )
    item = Item.new(
      resource_scope: input.fetch("resource_named") ? { "id" => "one" } : {},
      requested_durations: input.fetch("duration_requested") ? [ input.fetch("duration") ] : []
    )
    Permissions::SmartDecision.new(request:, item:, user: nil)
  end

  it "covers every combination in the model's finite domain" do
    expect(cases.size).to eq(6_912)
  end

  it "matches the real Ruby filters for every case" do
    cases.each_with_index do |example, index|
      input = example.except("offered")
      decision = decision_for(input)
      allow(Permissions::RuleDraft).to receive(:request_constraints).and_return({})

      breadth_allowed = decision.send(:breadths).include?(input.fetch("breadth"))
      duration_allowed = decision.send(:candidate_durations).include?(input.fetch("duration"))
      preview = Preview.new(draft: { subject: { type: input.fetch("subject_agent") ? "agent" : "user" } })
      subject_allowed = decision.send(:permitted?, input.fetch("duration"), preview, input.fetch("breadth"))
      offered = breadth_allowed && duration_allowed && input.fetch("catalog_allows") && subject_allowed

      expect(offered).to eq(example.fetch("offered")), "case #{index}: #{input.inspect}"
    end
  end
end
