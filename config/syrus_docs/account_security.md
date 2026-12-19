# Account security

## Password resets

A password-reset link can change the account password exactly once. After one
successful reset, submitting the same link again is refused, including when
the first reset used a different Syrus client or two submissions arrived at
the same time.

A successful password reset also signs the account out everywhere. Syrus
deletes browser sessions, revokes the personal API token, and disconnects
realtime clients. The CLI and desktop app therefore ask the user to sign in
again. Generate a new personal API token from **Credentials**, then run
`syrus login` or update the desktop app's saved credentials as appropriate.
