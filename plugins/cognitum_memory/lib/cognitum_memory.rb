module CognitumMemory
  extend Syrus::Host::PluginApi

  syrus_plugin "cognitum_memory" do
    requires_syrus nil
    experimental true
    display_name "Cognitum memory"
    description "Retrieves and, with confirmation, writes human-approved Cognitum memory."
    long_description "Cognitum memory connects a user's Cognitum account through Connected Accounts, adds matched human-approved Cognitum skills to Syrus prompts and chats, and lets a user explicitly confirm a memory write when the key grants write access. It does not import Cognitum material as Agent Memory entries or claim backup, import, deletion, purge, or review-selection support."
    homepage "https://www.lamlab.ai/cognitum"
    author "Thomas Kadauke"
    icon_url "/plugin-icons/cognitum_memory.svg"
    category "agent_capability"
    default_enabled false
    disableable true
    depends_on [ "connected_accounts" ]
    provides "connected_accounts:provider" => [ {
      provider: "CognitumMemory::ConnectedAccountProvider",
      key: "cognitum",
      display_name: "Cognitum",
      authorization_kind: "personal_token",
      capabilities: %w[authorization exchange_code refresh revoke identity validate],
      callback_route: "/api/v1/app/connected_accounts/callback/cognitum",
      supports_read_only: true,
      configuration: { api_origins: [ "https://www.cognitionus.com/api/integrations/claude-code/mcp/v1" ] },
      settings_notice: "Existing retrieval-only Cognitum connections stay retrieval-only. To write memories, reconnect with a key that grants write access, then turn off read-only mode for that account.",
      scopes: [ {
        key: "cognition.read",
        label: "Retrieve approved Cognitum memory",
        risk: "low",
        read_only: true,
        syrus_capabilities: [ "memory.read@v1" ]
      }, {
        key: "cognition.write",
        label: "Write approved Cognitum memory",
        risk: "medium",
        read_only: false,
        syrus_capabilities: [ "memory.write@v1" ]
      } ]
    } ]
    provides memory_store: "CognitumMemory::Store", key: :cognitum,
      provisional: %i[prompt_context chat_context_lines chat_instructions]
    toolkit chat_tools: "CognitumMemory::ChatToolSet", permissions: "CognitumMemory::PermissionProvider"
  end
end
