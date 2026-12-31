require "rails_helper"

# formal/fixtures/smart_decision.json exhausts the documented finite domain.
# Exercise the public options a user sees. The catalog preview is an independent
# model input, including whether the grant would name an agent.
RSpec.describe "SmartDecision model conformance" do
  cases = FormalConformance.cases("smart_decision")

  let_it_be(:user) { Factories.user }

  def decision_for(input)
    request = ChatPendingAction.new(
      user:, request_kind: "authorization_request", state: "pending",
      action: input.fetch("permission_action") ? Permissions::PermissionRequest::ACTION : "authorized_tool_call",
      runtime_role: input.fetch("coworker_role") ? AgentRole::COWORKER : AgentRole::CHAT_PLANNER,
      origin_type: input.fetch("origin_job") ? "Job" : "ChatSession",
      chat_session_id: input.fetch("chat_present") ? 1 : nil,
      payload: { "requested_duration" => input.fetch("request_maximum") }
    )
    item = request.authorization_items.build(
      kind: "operation", state: "pending", capability: "formal", operation: "formal.test",
      capability_version: 1, operation_version: 1,
      resource_scope: input.fetch("resource_named") ? { "id" => "one" } : {},
      requested_durations: input.fetch("duration_requested") ? [ input.fetch("duration") ] : []
    )
    Permissions::SmartDecision.new(request:, item:, user:)
  end

  it "covers every combination in the model's finite domain" do
    durations = %w[chat_session job permanent]
    expect_input_coverage(cases, breadth: %w[resource tool family], duration: durations, request_maximum: durations,
      flags: %w[catalog_allows chat_present coworker_role duration_requested origin_job permission_action resource_named subject_agent])
  end

  it "matches the real Ruby filters for every case" do
    preview = nil
    allow(Permissions::RuleDraft).to receive(:from_request_item).and_wrap_original do |original, **args|
      draft = original.call(**args)
      allow(draft).to receive(:preview).and_return(preview) if args.fetch(:item).capability == "formal"
      draft
    end
    allow(Permissions::Catalog).to receive(:find!).and_call_original
    allow(Permissions::Catalog).to receive(:find!).with(capability: "formal@v1", operation: "formal.test@v1")
      .and_raise(Permissions::Catalog::UnknownCapability)

    cases.each_with_index do |example, index|
      input = example.except("offered")
      preview = Permissions::RuleDraft::Preview.new(
        valid: input.fetch("catalog_allows"), errors: [], warnings: [], summary: "", ceiling: nil, examples: [], digest: "fixture",
        draft: { subject: { type: input.fetch("subject_agent") ? "agent" : "user" } }
      )
      offered = decision_for(input).options.any? do |option|
        option.values_at(:duration, :breadth) == input.values_at("duration", "breadth")
      end

      expect(offered).to eq(example.fetch("offered")), "case #{index}: #{input.inspect}"
    end
  end
end
