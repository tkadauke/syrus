require "rails_helper"

# An "approve once" authority (an invocation-duration lease) is bound to the
# capability, operation, effects and the argument fingerprint of the call the
# owner saw. The fingerprint does not name the tool, so a second tool sharing
# the operation is admitted by the same lease when its arguments normalize the
# same way.
RSpec.describe "Invocation authority binding" do
  def coworker_descriptor(tool_name)
    McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool_name == tool_name }.descriptor
  end

  it "admits a sibling tool of the same operation under a lease approved for another tool" do
    owner = Factories.user
    role = AgentRole::COWORKER_CHAT
    context = { subject_selector_type: "agent", subject_selector_id: "42", agent_id: 42, role: }
    arguments = { chat_session_id: 7 }
    approved = coworker_descriptor("list_chats")
    sibling = coworker_descriptor("read_chat_messages")

    lease = Permissions::AuthorityGrant.issue!(
      duration: :invocation, descriptor: approved, owner:, actor: owner,
      subject_selector_type: "agent", subject_selector_id: "42", role:, resource_scope: {}, context:, arguments:
    )
    result = Permissions::LeaseAuthorizer.call(
      descriptor: sibling, owner:, role:, resource_scope: {}, context:, arguments:
    )

    expect(result).to be_authorized
    expect(result.lease).to eq(lease)
  end
end
