import { routePrefix } from "../lib/routing"
import { PageHeading } from "../components/Heading"
import { useMutation, useQuery } from "@tanstack/react-query"
import type { FormEvent, KeyboardEvent, ReactNode } from "react"
import { useEffect, useRef, useState } from "react"
import { Trans } from "react-i18next"
import { Link, useLocation, useParams } from "react-router-dom"
import { useT } from "../hooks/useT"
import { usePageTitle } from "../hooks/usePageTitle"
import { authPrimaryButtonClass } from "../lib/buttonStyles"
import { NoticeToast } from "../components/NoticeToast"
import { CloseIcon } from "../components/CloseIcon"
import { PanelMessage } from "../components/PanelMessage"
import { CapsLockHint, EmailValidityHint, PasswordMatchHint, PasswordStrengthMeter } from "../components/PasswordFeedback"
import { Form, Select, Surface } from "../components/ui"
import {
  authenticateWithPasskey,
  fetchPasskeyAuthenticationOptions,
  fetchAuthState,
  fetchSignup,
  requestPasswordReset,
  resetPassword,
  signIn,
  signUp,
  validatePasswordReset,
  type SignupPayload
} from "../api/auth"
import { fetchPasskeyRegistrationOptions, registerPasskey } from "../api/passkeys"
import { isPasskeySupported, registerNewPasskey, signInWithPasskey } from "../lib/passkey"
import { errorMessage } from "../lib/errorMessage"
import { ApiError } from "../api/client"
import i18n, { supportedLocales, type SupportedLocale } from "../i18n"
import {
  detectBrowserLocale,
  dismissTeaching,
  markPublicLocaleReconciled,
  pendingPublicLocale,
  PUBLIC_LOCALE_STORAGE_KEY,
  readPublicLocale,
  teachingDismissed,
  writePublicLocale
} from "../i18n/publicLocale"

export function SignInRoute() {
  const { t } = useT("auth")
  usePageTitle(t("sign_in.title"))
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const [emailAddress, setEmailAddress] = useState("")
  const [password, setPassword] = useState("")
  const [capsLock, setCapsLock] = useState(false)
  const [passkeyError, setPasskeyError] = useState<string | null>(null)
  const [passkeyLoading, setPasskeyLoading] = useState(false)
  const authState = useQuery({ queryKey: ["auth", "status"], queryFn: fetchAuthState })
  const submit = useMutation({
    mutationFn: () => signIn({ email_address: emailAddress, password, locale: pendingPublicLocale() }),
    onSuccess: (payload) => finishAuthentication(prefix, payload.redirect_to)
  })

  function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    submit.mutate()
  }

  function trackCapsLock(event: KeyboardEvent<HTMLInputElement>) {
    setCapsLock(event.getModifierState("CapsLock"))
  }

  async function handlePasskeySignIn() {
    setPasskeyLoading(true)
    setPasskeyError(null)
    try {
      const redirectPath = await signInWithPasskey(fetchPasskeyAuthenticationOptions, (credential, challenge) =>
        authenticateWithPasskey(credential, challenge, pendingPublicLocale())
      )
      finishAuthentication(prefix, redirectPath)
    } catch (err) {
      if (err instanceof DOMException && err.name === "NotAllowedError") {
        // user cancelled — no error message needed
      } else {
        setPasskeyError(t("sign_in.passkey_error"))
      }
    } finally {
      setPasskeyLoading(false)
    }
  }

  return (
    <AuthShell title={t("sign_in.title")} subtitle={t("sign_in.subtitle")}>
      <form className="space-y-5" onSubmit={onSubmit}>
        {submit.isError ? <PanelMessage tone="error">{errorMessage(submit.error, t("sign_in.error"))}</PanelMessage> : null}
        <Field label={t("field.email")}>
          <Form.Input autoComplete="username" autoFocus onChange={(event) => setEmailAddress(event.target.value)} required type="email" value={emailAddress} />
          <EmailValidityHint email={emailAddress} />
        </Field>
        <Field label={t("field.password")}>
          <Form.Input
            autoComplete="current-password"
            maxLength={72}
            onChange={(event) => setPassword(event.target.value)}
            onKeyDown={trackCapsLock}
            onKeyUp={trackCapsLock}
            required
            type="password"
            value={password}
          />
          <CapsLockHint active={capsLock} />
        </Field>
        <div className="flex flex-col gap-3 sm:flex-row sm:items-center">
          <button className={authPrimaryButtonClass} disabled={submit.isPending} type="submit">
            {submit.isPending ? t("sign_in.submitting") : t("sign_in.submit")}
          </button>
          <Link className="text-sm text-gray-700 dark:text-gray-300 underline hover:no-underline" to={`${prefix}/passwords/new`}>
            {t("sign_in.forgot")}
          </Link>
        </div>
      </form>
      {isPasskeySupported() ? (
        <div className="mt-4">
          <div className="relative my-4">
            <div className="absolute inset-0 flex items-center">
              <div className="w-full border-t border-gray-300 dark:border-gray-600" />
            </div>
            <div className="relative flex justify-center text-sm">
              <span className="bg-white dark:bg-gray-900 px-2 text-gray-500 dark:text-gray-400">{t("sign_in.or")}</span>
            </div>
          </div>
          <button type="button" disabled={passkeyLoading} onClick={handlePasskeySignIn} className={authPrimaryButtonClass}>
            {passkeyLoading ? t("sign_in.passkey_submitting") : t("sign_in.passkey_submit")}
          </button>
          {passkeyError ? <p className="text-sm text-red-600 dark:text-red-400 mt-1">{passkeyError}</p> : null}
        </div>
      ) : null}
      {authState.data?.sign_in_providers.map((provider) => (
        <div className="mt-4" key={provider.key}>
          <div className="relative my-4">
            <div className="absolute inset-0 flex items-center">
              <div className="w-full border-t border-gray-300 dark:border-gray-600" />
            </div>
            <div className="relative flex justify-center text-sm">
              <span className="bg-white dark:bg-gray-900 px-2 text-gray-500 dark:text-gray-400">{t("sign_in.or")}</span>
            </div>
          </div>
          <a className={authPrimaryButtonClass} href={`${prefix}${provider.href}`}>
            {t("sign_in.provider_submit", { provider: provider.display_name })}
          </a>
        </div>
      ))}
    </AuthShell>
  )
}

export function SignUpRoute() {
  const { t } = useT("auth")
  usePageTitle(t("sign_up.title"))
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const signup = useQuery({
    queryKey: ["auth", "signup", location.search],
    queryFn: () => fetchSignup(location.search)
  })

  return (
    <AuthShell title={t("sign_up.title")} subtitle={t("sign_up.subtitle")}>
      {signup.isPending ? <PanelMessage>{t("sign_up.loading")}</PanelMessage> : null}
      {signup.isError ? <PanelMessage tone="error">{errorMessage(signup.error, t("sign_up.error_load"))}</PanelMessage> : null}
      {signup.isSuccess ? <SignUpForm payload={signup.data} prefix={prefix} /> : null}
    </AuthShell>
  )
}

function SignUpForm({ payload, prefix }: { payload: SignupPayload; prefix: string }) {
  const { t } = useT("auth")
  const [emailAddress, setEmailAddress] = useState(payload.invitation?.email_address || "")
  const [password, setPassword] = useState("")
  const [passwordConfirmation, setPasswordConfirmation] = useState("")
  const [redirectTo, setRedirectTo] = useState<string | null>(null)
  const [passkeyNudgePending, setPasskeyNudgePending] = useState(false)
  const submit = useMutation({
    mutationFn: () =>
      signUp({
        email_address: emailAddress,
        password,
        password_confirmation: passwordConfirmation,
        invitation_token: payload.invitation?.token,
        locale: pendingPublicLocale()
      }),
    onSuccess: (saved) => {
      if (isPasskeySupported()) {
        setRedirectTo(saved.redirect_to)
      } else {
        finishAuthentication(prefix, saved.redirect_to)
      }
    }
  })

  useEffect(() => {
    setEmailAddress(payload.invitation?.email_address || "")
  }, [payload.invitation?.email_address])

  function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    submit.mutate()
  }

  async function handlePasskeyNudge() {
    if (!redirectTo) return
    setPasskeyNudgePending(true)
    try {
      await registerNewPasskey("", fetchPasskeyRegistrationOptions, registerPasskey)
    } catch {
      // errors are non-fatal — proceed to redirect regardless
    } finally {
      finishAuthentication(prefix, redirectTo)
    }
  }

  function handleDismissNudge() {
    if (redirectTo) finishAuthentication(prefix, redirectTo)
  }

  if (!payload.allowed) {
    return (
      <PanelMessage tone="error">
        <Trans t={t} i18nKey="sign_up.invite_only" components={{ signin: <Link className="underline hover:no-underline" to={`${prefix}/session/new`} /> }} />
      </PanelMessage>
    )
  }

  if (redirectTo) {
    return (
      <div className="space-y-4">
        <PanelMessage tone="success">{t("sign_up.created")}</PanelMessage>
        <div className="rounded border border-brand/30 bg-brand/10 p-4">
          <p className="text-sm text-brand dark:text-brand-emphasis">{t("sign_up.passkey_nudge")}</p>
          <div className="mt-3 flex gap-2">
            <button className={`${authPrimaryButtonClass} text-sm`} disabled={passkeyNudgePending} onClick={handlePasskeyNudge} type="button">
              {passkeyNudgePending ? t("sign_up.passkey_nudge_adding") : t("sign_up.passkey_nudge_add")}
            </button>
            <button
              className="rounded border border-brand/40 px-3 py-2 text-sm font-medium text-brand hover:bg-brand/10 dark:text-brand-emphasis"
              disabled={passkeyNudgePending}
              onClick={handleDismissNudge}
              type="button"
            >
              {t("sign_up.passkey_nudge_dismiss")}
            </button>
          </div>
        </div>
      </div>
    )
  }

  return (
    <form className="space-y-5" onSubmit={onSubmit}>
      {payload.invitation ? <PanelMessage>{t("sign_up.accepting_invite", { email: payload.invitation.invited_by_email })}</PanelMessage> : null}
      {payload.first_signup ? <PanelMessage>{t("sign_up.first_admin")}</PanelMessage> : null}
      {submit.isError ? <PanelMessage tone="error">{errorMessage(submit.error, t("sign_up.error_create"))}</PanelMessage> : null}
      <Field label={t("field.email")}>
        <Form.Input autoComplete="username" autoFocus onChange={(event) => setEmailAddress(event.target.value)} required type="email" value={emailAddress} />
        <EmailValidityHint email={emailAddress} />
      </Field>
      <Field label={t("field.password")}>
        <Form.Input
          autoComplete="new-password"
          maxLength={72}
          onChange={(event) => setPassword(event.target.value)}
          required
          type="password"
          value={password}
        />
        <PasswordStrengthMeter password={password} />
      </Field>
      <Field label={t("field.confirm_password")}>
        <Form.Input
          autoComplete="new-password"
          maxLength={72}
          onChange={(event) => setPasswordConfirmation(event.target.value)}
          required
          type="password"
          value={passwordConfirmation}
        />
        <PasswordMatchHint confirmation={passwordConfirmation} password={password} />
      </Field>
      <div className="flex flex-col gap-3 sm:flex-row sm:items-center">
        <button className={authPrimaryButtonClass} disabled={submit.isPending} type="submit">
          {submit.isPending ? t("sign_up.submitting") : t("sign_up.submit")}
        </button>
        {/* No accounts exist yet on the first signup — nobody to sign in as. */}
        {payload.first_signup ? null : (
          <Link className="text-sm text-gray-700 dark:text-gray-300 underline hover:no-underline" to={`${prefix}/session/new`}>
            {t("sign_up.have_account")}
          </Link>
        )}
      </div>
    </form>
  )
}

export function PasswordRequestRoute() {
  const { t } = useT("auth")
  usePageTitle(t("password_request.title"))
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const [emailAddress, setEmailAddress] = useState("")
  const [notice, setNotice] = useState<string | null>(null)
  const submit = useMutation({
    mutationFn: () => requestPasswordReset(emailAddress),
    onSuccess: (payload) => setNotice(payload.message)
  })

  function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    setNotice(null)
    submit.mutate()
  }

  return (
    <AuthShell title={t("password_request.title")} subtitle={t("password_request.subtitle")}>
      <form className="space-y-5" onSubmit={onSubmit}>
        <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
        {submit.isError ? <PanelMessage tone="error">{errorMessage(submit.error, t("password_request.error"))}</PanelMessage> : null}
        <Field label={t("field.email")}>
          <Form.Input autoComplete="username" autoFocus onChange={(event) => setEmailAddress(event.target.value)} required type="email" value={emailAddress} />
          <EmailValidityHint email={emailAddress} />
        </Field>
        <div className="flex flex-col gap-3 sm:flex-row sm:items-center">
          <button className={authPrimaryButtonClass} disabled={submit.isPending} type="submit">
            {submit.isPending ? t("password_request.submitting") : t("password_request.submit")}
          </button>
          <Link className="text-sm text-gray-700 dark:text-gray-300 underline hover:no-underline" to={`${prefix}/session/new`}>
            {t("back_to_sign_in")}
          </Link>
        </div>
      </form>
    </AuthShell>
  )
}

export function PasswordResetRoute() {
  const { t } = useT("auth")
  usePageTitle(t("password_reset.title"))
  const params = useParams()
  const location = useLocation()
  const prefix = routePrefix(location.pathname)
  const token = params.token || ""
  const [password, setPassword] = useState("")
  const [passwordConfirmation, setPasswordConfirmation] = useState("")
  const invalidStateRef = useRef<HTMLDivElement>(null)
  const validation = useQuery({
    queryKey: ["password-reset-token", token],
    queryFn: () => validatePasswordReset(token),
    retry: false
  })
  const submit = useMutation({
    mutationFn: () => resetPassword(token, { password, password_confirmation: passwordConfirmation }),
    onSuccess: (payload) => assignWithPrefix(prefix, payload.redirect_to),
    onError: () => {
      setPassword("")
      setPasswordConfirmation("")
    }
  })
  const tokenError = validation.error ?? (submit.error instanceof ApiError && submit.error.code === "invalid_token" ? submit.error : null)

  useEffect(() => {
    if (tokenError) invalidStateRef.current?.focus()
  }, [tokenError])

  function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (validation.isPending || validation.isError || submit.isPending) return
    submit.mutate()
  }

  if (validation.isPending) {
    return (
      <AuthShell title={t("password_reset.title")} subtitle={t("password_reset.subtitle")}>
        <p aria-live="polite" role="status">
          {t("password_reset.validating")}
        </p>
      </AuthShell>
    )
  }

  if (tokenError) {
    return (
      <AuthShell title={t("password_reset.invalid_title")} subtitle={t("password_reset.invalid_subtitle")}>
        <div ref={invalidStateRef} role="alert" tabIndex={-1}>
          <PanelMessage tone="error">{errorMessage(tokenError, t("password_reset.invalid_error"))}</PanelMessage>
          <div className="mt-5 flex flex-col gap-3 sm:flex-row sm:items-center">
            <Link className={authPrimaryButtonClass} to={`${prefix}/passwords/new`}>
              {t("password_reset.request_new")}
            </Link>
            <Link className="text-sm text-gray-700 dark:text-gray-300 underline hover:no-underline" to={`${prefix}/session/new`}>
              {t("back_to_sign_in")}
            </Link>
          </div>
        </div>
      </AuthShell>
    )
  }

  return (
    <AuthShell title={t("password_reset.title")} subtitle={t("password_reset.subtitle")}>
      <form className="space-y-5" onSubmit={onSubmit}>
        {submit.isError ? <PanelMessage tone="error">{errorMessage(submit.error, t("password_reset.error"))}</PanelMessage> : null}
        <Field label={t("field.new_password")}>
          <Form.Input
            autoComplete="new-password"
            autoFocus
            maxLength={72}
            onChange={(event) => setPassword(event.target.value)}
            required
            type="password"
            value={password}
          />
          <PasswordStrengthMeter password={password} />
        </Field>
        <Field label={t("field.confirm_password")}>
          <Form.Input
            autoComplete="new-password"
            maxLength={72}
            onChange={(event) => setPasswordConfirmation(event.target.value)}
            required
            type="password"
            value={passwordConfirmation}
          />
          <PasswordMatchHint confirmation={passwordConfirmation} password={password} />
        </Field>
        <div className="flex flex-col gap-3 sm:flex-row sm:items-center">
          <button className={authPrimaryButtonClass} disabled={submit.isPending} type="submit">
            {submit.isPending ? t("password_reset.submitting") : t("password_reset.submit")}
          </button>
          <Link className="text-sm text-gray-700 dark:text-gray-300 underline hover:no-underline" to={`${prefix}/session/new`}>
            {t("back_to_sign_in")}
          </Link>
        </div>
      </form>
    </AuthShell>
  )
}

function AuthShell({ title, subtitle, children }: { title: string; subtitle?: string; children: ReactNode }) {
  // Vertically centered so sign-in reads as a proper entry screen (the
  // desktop shell lands here when signed out); the inner column keeps the
  // familiar max-w-xl card with left-aligned headings.
  return (
    <main aria-label={title} className="flex min-h-[70vh] flex-col items-center justify-center p-6">
      <div className="w-full max-w-xl space-y-6">
        <PublicLanguageSelector />
        <header>
          <PageHeading>{title}</PageHeading>
          {subtitle ? <p className="mt-2 text-sm leading-6 text-gray-600 dark:text-gray-400">{subtitle}</p> : null}
        </header>
        <section className="rounded border border-border bg-surface p-5">{children}</section>
      </div>
    </main>
  )
}

const localeNames: Record<SupportedLocale, string> = { en: "English", de: "Deutsch", la: "Latina" }

function PublicLanguageSelector() {
  const { t } = useT("auth")
  const initialPreference = readPublicLocale()
  const [locale, setLocale] = useState<SupportedLocale>(() => initialPreference?.locale ?? detectBrowserLocale())
  const [message, setMessage] = useState<"detected" | "saved" | null>(() => (initialPreference || teachingDismissed() ? null : "detected"))

  useEffect(() => {
    function sync(event: StorageEvent) {
      if (event.key !== PUBLIC_LOCALE_STORAGE_KEY) return
      const preference = readPublicLocale()
      if (!preference || preference.locale === locale) return
      setLocale(preference.locale)
      setMessage(null)
      void i18n.changeLanguage(preference.locale)
    }
    window.addEventListener("storage", sync)
    return () => window.removeEventListener("storage", sync)
  }, [locale])

  function changeLocale(nextLocale: SupportedLocale) {
    setLocale(nextLocale)
    setMessage("saved")
    writePublicLocale({ locale: nextLocale, pending: true })
    dismissTeaching()
    void i18n.changeLanguage(nextLocale)
  }

  function dismiss() {
    setMessage(null)
    dismissTeaching()
  }

  const descriptionId = message ? "public-language-message" : undefined
  return (
    <Surface className="relative" padding="sm">
      <div className="flex flex-wrap items-center gap-2">
        <svg aria-hidden="true" className="h-5 w-5 shrink-0 text-text-secondary" fill="none" viewBox="0 0 24 24" stroke="currentColor">
          <circle cx="12" cy="12" r="9" strokeWidth="1.8" />
          <path d="M3.5 9h17M3.5 15h17M12 3c2.2 2.5 3.3 5.5 3.3 9S14.2 18.5 12 21M12 3C9.8 5.5 8.7 8.5 8.7 12S9.8 18.5 12 21" strokeWidth="1.8" />
        </svg>
        <label className="text-sm font-medium text-text-primary" htmlFor="public-language">
          {t("language.label")}
        </label>
        <Select
          aria-describedby={descriptionId}
          className="min-h-10 flex-1"
          id="public-language"
          onChange={(event) => changeLocale(event.target.value as SupportedLocale)}
          value={locale}
        >
          {supportedLocales.map((option) => (
            <option key={option} value={option}>
              {localeNames[option]}
            </option>
          ))}
        </Select>
      </div>
      {message ? (
        <Surface className="mt-2 flex items-start gap-2 text-sm leading-5" padding="sm" variant="subtle">
          <p aria-live="polite" className="flex-1" id="public-language-message">
            {message === "detected" ? t("language.detected", { language: localeNames[locale] }) : t("language.saved")}
          </p>
          <button
            className="shrink-0 rounded p-1 hover:bg-surface-inset focus:outline-none focus:ring-2 focus:ring-brand"
            onClick={dismiss}
            type="button"
            aria-label={t("language.dismiss")}
          >
            <CloseIcon className="h-4 w-4" />
          </button>
        </Surface>
      ) : null}
    </Surface>
  )
}

function finishAuthentication(prefix: string, redirectTo: string) {
  const pending = pendingPublicLocale()
  if (pending) markPublicLocaleReconciled(pending)
  assignWithPrefix(prefix, redirectTo)
}

function Field({ label, children }: { label: string; children: ReactNode }) {
  return (
    <Form.Field>
      <Form.Label>{label}</Form.Label>
      {children}
    </Form.Field>
  )
}

// The JSON auth endpoints return app-root paths ("/onboarding", "/dashboard");
// when the SPA is mounted under /app-shell, keep the user inside that prefix
// instead of bouncing them out to the server-rendered root. Absolute URLs
// pass through verbatim — after_authentication_path can replay a stored
// request.url ("http://host/app-shell/jobs/5"), and gluing the prefix onto
// that would build a broken path. Exported for tests.
export function authRedirectTarget(prefix: string, path: string) {
  if (!prefix || !path.startsWith("/") || path.startsWith(prefix)) return path

  return `${prefix}${path}`
}

function assignWithPrefix(prefix: string, path: string) {
  window.location.assign(authRedirectTarget(prefix, path))
}
