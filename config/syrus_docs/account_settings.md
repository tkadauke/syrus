# Account settings and sign-in security

Each signed-in user manages personal profile details and sign-in security from
**Profile**. Email address, password, passkeys, and linked external sign-in
identities belong there. **Credentials** is reserved for integration
credentials such as GitHub and agent-provider access.

## Account actions

Use **Set time zone** for a manual time zone and **Reorder sidebar** to move
entries with the keyboard. **Change input sources** requires write access to
the selected repository. **Unregister device** stops push delivery to that
installation. Check the selected device before confirming.

Credential actions are available in **Credentials**. Enter tokens and keys
only in the settings form. Testing a pasted key does not save it. For a
fine-grained GitHub token, enter `owner/repo` when prompted and test again.
Reopen the action if the credential or connection changed in another tab.

**Create desktop token** provisions the Default API token only when one is missing.
The desktop app retrieves it automatically.

## Sensitive account changes

Changing an email address or password, and adding or removing a passkey,
requires a recent identity confirmation. Confirm with the account's current
password or one of its passkeys. An account that signs in through a linked
external provider can confirm through that provider, including when it has no
password or passkey.

A successful confirmation opens a ten-minute window. Further sensitive changes
within that window do not ask again. After the window expires, Syrus requires a
new confirmation before applying the change. This check is enforced by the
server even when a request does not come from the Profile page.

Email changes take effect immediately; Syrus does not send a verification
email. Changing an email address does not alter how an external sign-in
provider identifies or matches accounts.

## Agent-provider subscriptions

After first-run setup, **Settings → Credentials** lists every agent-provider
subscription by name. Use **Add subscription** to pick a provider and
authentication method, then connect through OAuth/login or paste a manual
credential. A provider can have several subscriptions. Names default to
`<Provider> - <account email>` when the login supplies an email, otherwise
`<Provider> - Subscription N`, and can be renamed at any time; routing rules
reference accounts by ID, so a rename never breaks them. Accounts referenced by
active workflows or provider sessions cannot be removed. Agent Settings keeps
agent defaults and links to this list. The guided per-provider cards only appear
during first-run onboarding.
