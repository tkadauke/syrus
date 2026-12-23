import { Button } from "../../components/Button"
import { useT } from "../../hooks/useT"
import type { PreviewAssetNotice, PreviewBroker, PreviewPrompt } from "./previewBroker"

// Trusted Syrus chrome. It is rendered by the Syrus app next to the preview
// iframe, never inside it: the previewed page cannot draw over it, read it,
// click it or answer it. Everything shown about the request is derived here
// from the request itself (the destination is parsed, not quoted from the
// page's own description).
export function PreviewCapabilityPrompt({ prompt, queued, broker }: { prompt: PreviewPrompt; queued: number; broker: PreviewBroker }) {
  const { t } = useT("chat")
  return (
    <div
      aria-label={t("preview_capability_title")}
      className="border-b border-warning-border bg-warning-bg px-3 py-2 text-sm text-warning-text"
      data-testid="preview-capability-prompt"
      role="alertdialog"
    >
      <p className="font-medium">{t("preview_capability_title")}</p>
      <p className="mt-0.5">{t(`preview_capability_${prompt.capability}`, { origin: prompt.origin ?? "", method: prompt.method ?? "GET" })}</p>
      {prompt.url ? <p className="mt-0.5 break-all font-mono text-xs opacity-80">{prompt.url}</p> : null}
      <p className="mt-1 text-xs opacity-80">{t("preview_capability_chrome_note")}</p>
      <div className="mt-2 flex flex-wrap items-center gap-2">
        {prompt.durations.map((duration) => (
          <Button key={duration} onClick={() => broker.decide(prompt.id, duration)} type="button">
            {t(`preview_capability_allow_${duration}`)}
          </Button>
        ))}
        <Button onClick={() => broker.decide(prompt.id, "deny")} type="button" variant="secondary">
          {t("preview_capability_deny")}
        </Button>
        {queued > 0 ? <span className="text-xs">{t("preview_capability_queued", { count: queued })}</span> : null}
      </div>
    </div>
  )
}

export function PreviewBlockedResourceNotice({ notice, broker }: { notice: PreviewAssetNotice; broker: PreviewBroker }) {
  const { t } = useT("chat")
  return (
    <div
      className="flex flex-wrap items-center gap-2 border-b border-border bg-surface-raised px-3 py-1.5 text-xs text-text-secondary"
      data-testid="preview-blocked-resource"
      role="status"
    >
      <span>{t("preview_blocked_resource", { origin: notice.origin })}</span>
      <Button onClick={() => void broker.allowAsset(notice.origin, "session")} type="button">
        {t("preview_blocked_allow_session")}
      </Button>
      <Button onClick={() => void broker.allowAsset(notice.origin, "always")} type="button">
        {t("preview_blocked_allow_always")}
      </Button>
      <Button onClick={() => broker.dismissNotice(notice.origin)} type="button">
        {t("preview_blocked_dismiss")}
      </Button>
    </div>
  )
}
