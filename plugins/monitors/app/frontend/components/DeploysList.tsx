import { RelativeTimestamp } from "@app/components/RelativeTimestamp"
import { useT } from "@app/hooks/useT"

import type { DeployEntry } from "../api/monitors"

// The deploys of a target, oldest first: the revision it moved from and to,
// how the deploy was learned and when. Renders nothing for an empty list, so a
// caller can place it unconditionally.
export function DeploysList({ deploys, label }: { deploys: DeployEntry[]; label: string }) {
  const { t } = useT("monitors")
  if (deploys.length === 0) return null

  return (
    <div className="space-y-1 text-sm" data-testid="deploys-list">
      <p className="font-medium text-text-primary">{label}</p>
      <ul aria-label={label} className="space-y-1">
        {deploys.map((deploy) => (
          <li className="flex flex-wrap items-center gap-2 text-text-muted" key={deploy.id}>
            <span className="font-mono text-text-primary">
              {deploy.old_revision ? t("deploy_revision_change", { from: deploy.old_revision, to: deploy.new_revision }) : deploy.new_revision}
            </span>
            <span>{t(`deploy_source_${deploy.source}`)}</span>
            <RelativeTimestamp fallback="—" value={deploy.occurred_at} />
          </li>
        ))}
      </ul>
    </div>
  )
}
