import type { PublicKeyCredentialRequestOptionsJSON, PublicKeyCredentialWithAssertionJSON } from "@github/webauthn-json"
import { deleteJson, getJson, patchJson, postJson } from "./client"
import type { SupportedLocale } from "../i18n"

export type SignupPayload = {
  allowed: boolean
  first_signup: boolean
  signups_open: boolean
  invitation: {
    token: string
    email_address: string
    invited_by_email: string
  } | null
}

export type AuthRedirectPayload = {
  redirect_to: string
  message?: string
}

export type PublicAuthState = {
  sign_in_providers: Array<{ key: string; display_name: string; href: string }>
}

export function fetchAuthState() {
  return getJson<PublicAuthState>("/api/v1/app/auth/status")
}

export type PasswordRequestPayload = {
  message: string
  redirect_to: string
}

export type PasswordResetValidationPayload = {
  usable: true
}

export function fetchSignup(search = "") {
  return getJson<SignupPayload>(`/api/v1/app/auth/signup${search}`)
}

export function signIn(values: { email_address: string; password: string; locale?: SupportedLocale }) {
  return postJson<AuthRedirectPayload>("/api/v1/app/auth/session", values)
}

export function signOut() {
  return deleteJson<AuthRedirectPayload>("/api/v1/app/auth/session")
}

export function signUp(values: {
  email_address: string
  password: string
  password_confirmation: string
  invitation_token?: string
  locale?: SupportedLocale
}) {
  return postJson<AuthRedirectPayload>("/api/v1/app/auth/users", { user: values })
}

export function requestPasswordReset(emailAddress: string) {
  return postJson<PasswordRequestPayload>("/api/v1/app/auth/passwords", { email_address: emailAddress })
}

export function validatePasswordReset(token: string) {
  return getJson<PasswordResetValidationPayload>(`/api/v1/app/auth/passwords/${encodeURIComponent(token)}`)
}

export function resetPassword(token: string, values: { password: string; password_confirmation: string }) {
  return patchJson<AuthRedirectPayload>(`/api/v1/app/auth/passwords/${encodeURIComponent(token)}`, values)
}

export function fetchPasskeyAuthenticationOptions() {
  return getJson<PublicKeyCredentialRequestOptionsJSON>("/api/v1/app/passkeys/authentication_options")
}

export function authenticateWithPasskey(credential: PublicKeyCredentialWithAssertionJSON, challenge: string, locale?: SupportedLocale) {
  return postJson<AuthRedirectPayload>("/api/v1/app/passkeys/authenticate", { credential, challenge, locale })
}
