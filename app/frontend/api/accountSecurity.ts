import type { PublicKeyCredentialRequestOptionsJSON, PublicKeyCredentialWithAssertionJSON } from "@github/webauthn-json"
import { getJson, patchJson, postJson } from "./client"

export type AccountSecurityState = {
  sudo_mode: boolean
  expires_in: number
  password: boolean
  passkey: boolean
  sign_in_providers: Array<{ key: string; display_name: string; href: string }>
}

export function fetchAccountSecurity() {
  return getJson<AccountSecurityState>("/api/v1/app/account_security")
}

export function confirmAccountPassword(password: string) {
  return postJson<AccountSecurityState>("/api/v1/app/account_security/confirm_password", { password })
}

export function fetchAccountSecurityPasskeyOptions() {
  return getJson<PublicKeyCredentialRequestOptionsJSON>("/api/v1/app/account_security/passkey_options")
}

export function confirmAccountPasskey(credential: PublicKeyCredentialWithAssertionJSON, challenge: string) {
  return postJson<AccountSecurityState>("/api/v1/app/account_security/confirm_passkey", { credential, challenge })
}

export function updateAccountSecurity(values: { email_address?: string; password?: string; password_confirmation?: string }) {
  return patchJson<{ user: { email_address: string }; message: string }>("/api/v1/app/account_security", values)
}
