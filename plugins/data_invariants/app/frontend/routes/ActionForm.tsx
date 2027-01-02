import { useState } from "react"
import { createRoot } from "react-dom/client"
import { MemoryRouter } from "react-router-dom"
import { QueryClient, QueryClientProvider, useIsMutating } from "@tanstack/react-query"
import { Modal } from "@app/components/Modal"
import { Button } from "@app/components/ui"
import type { ActionResult } from "@app/pluginSdk"
import { useT } from "@app/hooks/useT"
import { ActionCompletion, ActionReview, root } from "./Editor"
import { FormContent } from "./Rules"

function Dialog({ label, close }: { label: string; close: () => void }) {
  const { t } = useT("data_invariants")
  const [reviewing, setReviewing] = useState(false)
  const busy = useIsMutating() > 0
  return (
    <Modal
      open
      label={label}
      closeOnEscape={!reviewing}
      onClose={() => !busy && !reviewing && close()}
      className="max-h-[85dvh] w-full max-w-2xl overflow-y-auto rounded-xl bg-surface p-5 shadow-xl"
    >
      <div className="mb-4 flex items-center gap-3 border-b border-border pb-4">
        <span aria-hidden="true" className="font-bold text-brand">
          &gt;
        </span>
        <h2 className="min-w-0 flex-1 text-lg font-semibold">{label}</h2>
        <kbd className="rounded border border-border px-1 text-xs">{t("escapeKey")}</kbd>
      </div>
      <ActionReview.Provider value={setReviewing}>
        <FormContent />
      </ActionReview.Provider>
      <div className="mt-4 flex justify-start border-t border-border pt-3">
        <Button variant="secondary" disabled={busy} onClick={close}>
          {t("back")}
        </Button>
      </div>
    </Modal>
  )
}

// The adapter runs outside the route tree. Keep the draft, query cache and
// dialog local to this invocation, including when the underlying page changes.
export function openForm(url: string, label: string, signal: AbortSignal): Promise<ActionResult> {
  signal.throwIfAborted()
  const client = new QueryClient({ defaultOptions: { queries: { refetchOnWindowFocus: false } } })
  const view = createRoot(document.createElement("div"))
  return new Promise<ActionResult>((resolve) => {
    let result: ActionResult = { status: "cancelled" }
    function close() {
      signal.removeEventListener("abort", close)
      resolve(result)
    }
    signal.addEventListener("abort", close, { once: true })
    view.render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={[url]}>
          <ActionCompletion.Provider
            value={(outcome) => {
              if (outcome !== "cancelled") result = { status: "completed", invalidate: [root] }
              if (outcome !== "report") close()
            }}
          >
            <Dialog label={label} close={close} />
          </ActionCompletion.Provider>
        </MemoryRouter>
      </QueryClientProvider>
    )
  }).finally(() => {
    view.unmount()
    client.clear()
  })
}
