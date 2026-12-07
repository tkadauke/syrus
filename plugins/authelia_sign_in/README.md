# Authelia sign-in

Enable the plugin and set `OIDC_ISSUER`, `OIDC_CLIENT_ID`, and
`OIDC_CLIENT_SECRET`. Register the confidential client for authorization-code
flow with PKCE (S256), `client_secret_basic`, and scopes `openid profile email
groups`.

The redirect URI is exactly `https://<syrus-host>/auth/authelia/callback` (with
any configured Syrus route prefix before `/auth`). When any required variable
is unset, the provider contributes no login button and its routes return 404.
