require "rails_helper"

# An "approve once" authority (an invocation-duration lease) is bound to the
# capability, operation, effects and the argument fingerprint of the call the
# owner saw. Each tool on a surface has its own operation, so a second tool
# cannot spend the lease even when its arguments normalize the same way.
RSpec.describe "Invocation authority binding" do
  def coworker_descriptor(tool_name)
    McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool_name == tool_name }.descriptor
  end

  it "does not admit a sibling tool under a lease approved for another tool" do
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

    expect(result).not_to be_authorized
    expect(result.lease).to be_nil
    expect(lease.reload.used_count).to eq(0)
  end
end
