# Connected accounts

Connected Accounts is an experimental, default-disabled plugin that stores safe metadata for user-owned external accounts and keeps OAuth or personal API-token payloads encrypted in Credential Store.

Tool plugins request block-scoped access through `ConnectedAccounts::AccountClient`. Access is refused unless the account is connected, belongs to the invoking user, permits the requested acting mode and scopes, and the permission system supplied an authorized invocation reference. Tokens are held in memory only and are redacted from results and errors.

Administrators can also manage instance-owned accounts for providers that declare token entry. The secret is validated before it is stored by Credential Store and is never displayed again; administrators see only its safe label and status and can rotate or disconnect it. Instance accounts have no user owner, allow only `as_service`, and are hidden from non-administrators and permission authoring.

A token provider pins its API origin in its manifest (`configuration.api_origins`); that origin becomes the stored credential's target constraint and instance configuration cannot widen it. The provider's `identity` result becomes the account's default label when the administrator supplies none. Rotating a token (connecting the same provider again) revokes the previous credential, so a long-lived consumer that polls the account's credential identity can notice the change and reconnect. The previous token is revoked at the provider only after the new one is saved, so a rotation that fails keeps the previous token working. The bundled Telegram and Discord plugins are token providers: each pastes a bot token on **Admin → Connected accounts**, uses it only as a named platform service, and migrates a token from the old application setting automatically.

Named platform services can use an instance account without an agent invocation only through the broker's system path. The provider or core must register the exact service identity and a fixed `system_invoke` implementation; during registration the broker injects an opaque binding into that service. The service must present that binding, a non-empty purpose, and its requested scopes, target, and input for each block-scoped lease. The broker invokes the registered implementation and never yields credential access to caller-supplied code. Identity strings alone grant nothing, every lease records the registered identity and purpose, and other plugins cannot use the public broker API as a confused deputy. This path does not accept user-owned accounts, coworker calls, interactive agents, other acting modes, or direct Credential Store access. Syrus plugins execute in-process and are trusted installation-time code: reflection, monkey-patching, and process-memory attacks are deliberately outside this API boundary's threat model.

Users manage their accounts under **Settings → Connected accounts**. The page shows connection status, granted scopes, the read-only ceiling, last use, disconnect, and reauthorization controls. The administrator can enable `as_owner` separately in the Connected Accounts provider configuration; it is off by default. `as_self` and `as_service` remain the normal acting modes.

A provider may declare `authorization_kind: "personal_token"` when each user supplies their own API token. The settings page validates the token through the provider, resolves a safe identity label when available, and stores the credential with user scope and provider-manifest API origins. Users can rotate or disconnect only their own token. The raw value is accepted only in the create or rotation request and is absent from responses and audit metadata. Personal-token providers are never offered by the administrator's instance-account flow; `authorization_kind: "token"` remains reserved for instance-owned service accounts.

Coworker access has an additional instance-wide `coworker_connected_accounts` feature gate, off by default. Enabling it is appropriate only after coworker sandboxing, confirmation for edits to standing instruction files, and unified permission enforcement for coworkers are deployed. The broker checks this gate at credential-use time, so a direct or plugin caller cannot bypass it.

Before access is yielded, the client validates the stored token expiry. Expired tokens are replaced atomically through Credential Store when the account provider has configured a refresh handler; otherwise access fails closed. Invalid, missing, or still-expired replacement tokens are rejected without replacing the stored credential.

Connections use authorization code with PKCE. The opaque state is bound to the signed-in user and browser session, expires after ten minutes, and can be consumed only once. The callback stores access and refresh material together as one encrypted Credential Store value. Providers may return fewer scopes than requested; the recorded grant and ceiling are reduced to the scopes actually returned.

The bundled generic OAuth 2 provider is configured per instance with HTTPS authorization, token, identity, optional validation and revocation endpoints, a client ID and encrypted secret, a scope catalog, the subset of those scopes that is safe for read-only connections, and permitted API origins. Its configured scope catalog is the source of the scopes offered by its connect flow; read-only scope membership is explicit and never inferred from a scope's spelling. Its API origins become URL-prefix constraints on every stored credential.

A maintenance job refreshes credentials shortly before expiry under Credential Store's row lock and probes provider health. Temporary provider failures use bounded job backoff. Invalid refresh authorization and unhealthy validation move the account to `needs_reauth`. Disconnect attempts provider revocation, then always revokes the local credential and marks the account revoked; provider failures are recorded without token material.

## Adding an account provider

A service plugin contributes to the hosted `connected_accounts:provider` extension point. The manifest declaration is the source of truth for the provider key and display name, callback path, read-only support, capabilities, and scope catalog. Every scope supplies a human label, a risk (`low`, `medium`, `high`, or `critical`), and the Syrus capabilities it enables.

```ruby
provides "connected_accounts:provider" => [
  {
    provider: "ExampleService::AccountProvider",
    key: "example",
    display_name: "Example Service",
    capabilities: %w[authorization exchange_code refresh revoke identity validate events],
    callback_route: "/connected_accounts/callback/example",
    authorization_kind: "oauth",
    supports_read_only: true,
    scopes: [
      { key: "records.read", label: "Read records", risk: "low", read_only: true, syrus_capabilities: [ "records.read@v1" ] }
    ]
  }
]
```

The provider implements one class method per declared capability. Each method accepts exactly one context object from `ConnectedAccounts::Provider`; positional argument lists are not part of the contract. `authorization`, `exchange_code`, `refresh`, `revoke`, `identity`, and `validate` are required. `events` is provisional and optional, but must be implemented when declared. Invalid declarations and missing methods are withheld and degrade the contributing plugin in plugin health.

`authorization_kind` is `oauth` by default. Use `personal_token` for user-owned API keys entered in user settings, or `token` only for an instance-owned service identity managed by an administrator. These modes are separate provider contracts and cannot be converted into one another by either settings surface.

The capability contexts and results are:

| Capability | Context fields | Result |
| --- | --- | --- |
| `authorization` | `redirect_uri`, opaque `state`, `requested_scopes`, and `read_only` | A hash containing `authorize_url`. A non-OAuth provider may return the URL or instruction flow it uses for its trivial authorization step. |
| `exchange_code` | Provider callback `code` and the original `redirect_uri` | A token hash containing `access_token`; include `refresh_token` and `expires_in` when the service supplies them. |
| `refresh` | The current `tokens` hash | A replacement token hash containing `access_token` and preserving or replacing the other usable token fields. |
| `revoke` | The current `tokens` hash | A hash containing boolean `revoked`. |
| `identity` | `access_token` | A hash containing the human-readable external identity `label`. |
| `validate` | `access_token` | A health result containing boolean `healthy` and a safe, non-secret `message`. |
| `events` | Request `headers` and raw request `body` | After verifying authenticity, a normalized hash containing `event_id`, `event_type`, and `data`. Invalid signatures must fail closed. |

Token-bearing `exchange_code` and `refresh` results are returned only to the Connected Accounts broker. Providers must not log token material or include it in exceptions, user-visible output, or other external results. The manifest scope catalog constrains `requested_scopes`: each entry has a provider scope `key`, a human `label`, its `risk`, an explicit boolean `read_only`, and the `syrus_capabilities` that scope enables. `callback_route` must be an absolute path owned by the contributing plugin, and `supports_read_only` states whether the authorization flow can limit the resulting connection to scopes marked `read_only`. The generic provider takes the equivalent read-only subset from its instance configuration.

Provider gems can require `connected_accounts/provider_test_kit` and run the shared `"a connected accounts provider"` examples with their declaration and provider. The fake provider bundled with Connected Accounts is the executable reference implementation.

## Capability names and granularity

Service plugins name capabilities for the user-facing concept rather than for a vendor or HTTP endpoint: for example `mail.read@v1`, not `google.gmail.messages.list`. Acting identity is a separate, explicit `acting_mode` in the `connected_account` resource scope; capability names must not hide whether an operation runs as self, a service identity, or the account owner.

Each service splits authority at least into read/search, draft or private creation, actions that send/share/invite or otherwise reach other people, delete, and administration. Operations that affect another person default to `ask`, with `maximum_autonomy: :invocation` and invocation-only authority durations. A plugin may define typed `sub_resources` inside the connected-account scope (mailboxes, calendars, drives, channels, and similar service concepts), while account selection and acting mode retain their common broker semantics.

Revoked and failed account records, their encrypted Credential Store records, and their broker audit rows follow the instance retention policy. Credential Store's purge contribution also removes credentials and audit rows belonging to Connected Accounts after this plugin is uninstalled.

## Find settings in Admin

Search Admin settings for a field such as **Client ID** or **Provider token** and select the provider shown in the result. Syrus opens that provider’s form. Managed providers expose only their editable settings. Saved account labels, tokens and client secrets are excluded from search.
