require "rails_helper"

# Conformance for GrantEscalation.lean. The fixture spans all three concrete
# escalation predicates, confirmed and unconfirmed calls, and every ordered
# combination of off/confirm/auto below a catalog maximum.
RSpec.describe "coworker grant escalation model conformance" do
  cases = FormalConformance.cases("coworker_grant_escalation")
  let_it_be(:owner) { Factories.user }
  let(:rules) { instance_double(Coworkers::PermissionRules) }
  let(:coworker) do
    instance_double(Coworkers::Coworker, owner_user_id: owner.id, permission_rules: rules)
  end

  def policy(rank) = %w[off queue confirm auto].fetch(rank)

  cases.each do |example|
    detector, current_rank, target_rank, maximum_rank, escalated, confirmed =
      example.values_at("detector", "current", "target", "maximum", "escalated", "confirmed")

    it "#{detector}: #{current_rank} to #{target_rank}, maximum #{maximum_rank}, " \
       "#{escalated ? 'wider' : 'not wider'}, #{confirmed ? 'confirmed' : 'unconfirmed'}" do
      current_scope = detector == "scope" ? 1 : nil
      target_scope = detector == "scope" && escalated ? 2 : current_scope
      current_constraints = detector == "constraints" ? { "confirm_paths" => %w[SOUL.md AGENTS.md] } : {}
      target_constraints = if detector == "constraints"
        { "confirm_paths" => escalated ? [ "SOUL.md" ] : %w[SOUL.md AGENTS.md NOTES.md] }
      else
        {}
      end
      entry = { capability: "workspace.files", approval_policy: policy(current_rank),
                constraints: current_constraints, scope: current_scope }
      allow(rules).to receive(:entries).and_return([ entry ])
      allow(rules).to receive(:update!)
      descriptor = instance_double(Coworkers::GrantCatalog::Descriptor,
        maximum_policy: policy(maximum_rank), scopeable?: detector == "scope")
      allow(descriptor).to receive(:valid_scope?).with(target_scope, user: owner).and_return(true)
      allow(Coworkers::GrantCatalog).to receive(:fetch).with("workspace.files").and_return(descriptor)

      call = lambda do
        described_class = Coworkers::GrantUpdate
        described_class.call(owner:, coworker:, capability: "workspace.files", approval_policy: policy(target_rank),
          constraints: target_constraints, scope: target_scope, confirmed:)
      end
      applied = begin
        call.call
        true
      rescue Coworkers::GrantUpdate::ConfirmationRequired, ArgumentError
        false
      end

      expect(applied).to eq(example.fetch("applied"))
      if applied
        expect(rules).to have_received(:update!).with(hash_including(approval_policy: policy(target_rank)))
      else
        expect(rules).not_to have_received(:update!)
      end
    end
  end

  it "executes the real update only when the pending escalation is confirmed" do
    coworker = Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-grant-proof",
      workspace_repo: "git@example.com:workspace.git")
    chat = ChatSession.create!(user: owner)
    action = chat.pending_actions.create!(action: "escalate_coworker_grants", requested_by: "agent", payload: {
      "coworker_id" => coworker.id, "handle" => coworker.handle,
      "grants" => [ { "capability" => "workspace.files", "policy" => "confirm" } ]
    })

    expect(coworker.permission_rules.entries.find { |entry| entry[:capability] == "workspace.files" })
      .to include(approval_policy: "off")
    expect(action.confirm!).to be true
    expect(coworker.permission_rules.entries).to include(hash_including(capability: "workspace.files", approval_policy: "confirm"))
  end
end
