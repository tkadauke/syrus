# Account security

## Personal API tokens

Under **Credentials → API tokens**, give each device or script a unique name
and select **Generate token**. Use the copy icon beside the new token
before leaving the page. Each token has the full permissions of its owner.
**Rotate token** replaces the selected
value. **Revoke** stops access through that token immediately. Other tokens
keep working. Existing tokens appear as **Default**, which desktop setup also
uses. Password resets revoke all personal API tokens.

## Password resets

A password-reset link can change the account password exactly once. After one
successful reset, submitting the same link again is refused, including when
the first reset used a different Syrus client or two submissions arrived at
the same time.

A successful password reset also signs the account out everywhere. Syrus
deletes browser sessions, revokes all personal API tokens, and disconnects
realtime clients. The CLI and desktop app therefore ask the user to sign in
again. Generate a new personal API token from **Credentials**, then run
`syrus login` or update the desktop app's saved credentials as appropriate.
