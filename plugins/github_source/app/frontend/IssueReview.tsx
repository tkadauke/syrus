import { useState } from "react"
import { createRoot } from "react-dom/client"
import { Button } from "@app/components/Button"
import { Input } from "@app/components/Input"
import { Modal } from "@app/components/Modal"
import { useT } from "@app/hooks/useT"

export type IssueReviewData = {
  slug: string
  trigger_label: string
  issues: { number: number; title: string }[]
}

type Props = {
  review: IssueReviewData
  delegate: boolean
  onCancel: () => void
  onApprove: (label: string) => void
}

export function IssueReview({ review, delegate, onCancel, onApprove }: Props) {
  const { t } = useT("github_source")
  const [label, setLabel] = useState("")
  const [confirming, setConfirming] = useState(!delegate)
  const title = delegate ? t(review.issues.length > 1 ? "actions.delegateSelected" : "actions.delegate") : t("actions.closeSelected")
  return (
    <Modal
      key={confirming ? "confirm" : "form"}
      open
      label={title}
      onClose={onCancel}
      className="max-h-[85dvh] w-full max-w-lg overflow-auto rounded-lg bg-surface p-5 shadow-lg"
    >
      <h2 className="text-lg font-semibold">{title}</h2>
      <p className="my-2 break-words font-medium">{review.slug}</p>
      <ul className="mb-4 max-h-[32dvh] space-y-1 overflow-auto text-sm">
        {review.issues.map((issue) => (
          <li className="break-words" key={issue.number}>
            #{issue.number} {issue.title}
          </li>
        ))}
      </ul>
      {delegate && <p className="break-words">{t("actions.applyLabel", { label: review.trigger_label })}</p>}
      {!confirming ? (
        <form
          onSubmit={(event) => {
            event.preventDefault()
            if (label === review.trigger_label) setConfirming(true)
          }}
        >
          <label className="mt-3 block">
            {t("actions.enterLabel")}
            <Input required value={label} onChange={(event) => setLabel(event.target.value)} />
          </label>
          <div className="mt-4 flex flex-wrap justify-end gap-2">
            <Button variant="secondary" type="button" onClick={onCancel}>
              {t("actions.cancel")}
            </Button>
            <Button type="submit" disabled={label !== review.trigger_label}>
              {t("actions.review")}
            </Button>
          </div>
        </form>
      ) : (
        <div className="mt-4 flex flex-wrap justify-end gap-2">
          <Button variant="secondary" onClick={onCancel}>
            {t("actions.cancel")}
          </Button>
          <Button variant={delegate ? "primary" : "danger"} onClick={() => onApprove(label)}>
            {title}
          </Button>
        </div>
      )}
    </Modal>
  )
}

// Explicit picks can originate on any route, outside the repository tab.
export function reviewDelegation(review: IssueReviewData, signal: AbortSignal) {
  return new Promise<string | undefined>((resolve) => {
    if (signal.aborted) return resolve(undefined)
    const root = createRoot(document.createElement("div"))
    const cancel = () => finish(undefined)
    function finish(label: string | undefined) {
      signal.removeEventListener("abort", cancel)
      root.unmount()
      resolve(label)
    }
    signal.addEventListener("abort", cancel, { once: true })
    root.render(<IssueReview review={review} delegate onCancel={cancel} onApprove={finish} />)
  })
}
