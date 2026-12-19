# Account settings and sign-in security

Each signed-in user manages personal profile details and sign-in security from
**Profile**. Email address, password, passkeys, and linked external sign-in
identities belong there. **Credentials** is reserved for integration
credentials such as GitHub and agent-provider access.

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
