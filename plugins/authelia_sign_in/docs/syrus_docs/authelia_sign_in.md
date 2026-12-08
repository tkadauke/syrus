# Authelia sign-in

The Authelia sign-in plugin lets existing Syrus users authenticate through an
OpenID Connect provider. Set `OIDC_ISSUER`, `OIDC_CLIENT_ID`, and
`OIDC_CLIENT_SECRET`; if any are absent, no button is shown and the provider
routes are unavailable.

Register `https://<syrus-host>/auth/authelia/callback`, including any configured
route prefix, as the redirect URI. Use authorization code flow with S256 PKCE,
`client_secret_basic`, and scopes `openid profile email groups`.

On first use, Syrus links only a verified provider email that already belongs
to a Syrus user; it never creates a user. Later sign-ins match the stable
provider subject, so the link survives provider email changes. Linked
identities appear in account settings and in administrator user details.
