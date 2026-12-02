# Cognition memory

The bundled Cognition memory plugin retrieves matched, human-approved Cognition skills for the current user's Syrus implementation prompts and chats. Enable Connected Accounts first, enable Cognition memory, and add the user's scoped Cognition personal key under **Settings → Connected accounts**.

The key is brokered in memory for each bounded request to Cognition's authenticated MCP endpoint. It is never placed in a prompt or logged by the plugin. Accounts and retrieved context are isolated by Syrus user. Authentication failures, revoked keys, rate limits, timeouts, malformed responses, and no-match responses produce no injected context so prompt and chat work can continue safely.

Cognition remains the authority for approval. Syrus injects only returned approved context and does not turn imported material into Agent Memory entries or team skills. The plugin declares prompt context, pinned chat context, and chat instructions. It does not declare backup, import, selective deletion, bulk purge, protected-review selection, or write capabilities.
