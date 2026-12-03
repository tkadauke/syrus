module CognitionMemory
  extend Syrus::Host::PluginApi

  syrus_plugin "cognition_memory" do
    requires_syrus nil
    experimental true
    display_name "Cognition memory"
    description "Retrieves and, with confirmation, writes human-approved Cognition memory."
    long_description "Cognition memory connects a user's Cognition account through Connected Accounts, adds matched human-approved Cognition skills to Syrus prompts and chats, and lets a user explicitly confirm a memory write when the key grants write access. It does not import Cognition material as Agent Memory entries or claim backup, import, deletion, purge, or review-selection support."
    homepage "https://www.lamlab.ai/cognition"
    author "Thomas Kadauke"
    icon_url "/plugin-icons/cognition_memory.svg"
    category "agent_capability"
    default_enabled false
    disableable true
    depends_on [ "connected_accounts" ]
    provides "connected_accounts:provider" => [ {
      provider: "CognitionMemory::ConnectedAccountProvider",
      key: "cognition",
      display_name: "Cognition",
      authorization_kind: "personal_token",
      capabilities: %w[authorization exchange_code refresh revoke identity validate],
      callback_route: "/api/v1/app/connected_accounts/callback/cognition",
      supports_read_only: true,
      configuration: { api_origins: [ "https://www.cognitionus.com/api/integrations/claude-code/mcp/v1" ] },
      settings_notice: "Existing retrieval-only Cognition connections stay retrieval-only. To write memories, reconnect with a key that grants write access, then turn off read-only mode for that account.",
      scopes: [ {
        key: "cognition.read",
        label: "Retrieve approved Cognition memory",
        risk: "low",
        read_only: true,
        syrus_capabilities: [ "memory.read@v1" ]
      }, {
        key: "cognition.write",
        label: "Write approved Cognition memory",
        risk: "medium",
        read_only: false,
        syrus_capabilities: [ "memory.write@v1" ]
      } ]
    } ]
    provides memory_store: "CognitionMemory::Store", key: :cognition,
      provisional: %i[prompt_context chat_context_lines chat_instructions]
    toolkit chat_tools: "CognitionMemory::ChatToolSet", permissions: "CognitionMemory::PermissionProvider"
  end
end
