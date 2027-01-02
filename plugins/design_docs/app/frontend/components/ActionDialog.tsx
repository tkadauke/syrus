import { ApiError } from "@app/api/client"
import { createRoot } from "react-dom/client"
import { useState, type ReactNode } from "react"
import { Button } from "@app/components/Button"
import { useT } from "@app/hooks/useT"
import type { ActionResult } from "@app/pluginSdk"
import { errorMessage } from "@app/lib/errorMessage"

type Options = {
  title: string
  target?: string
  body: ReactNode
  submit?: string
  validate?(form: FormData): string | undefined
  save?(form: FormData): Promise<ActionResult>
}

function ActionForm({ options, close }: { options: Options; close(result: ActionResult): void }) {
  const { t } = useT("design_docs")
  const [pending, setPending] = useState(false)
  const [error, setError] = useState<{ message: string; correctable: boolean }>()
  return (
    <form
      aria-busy={pending}
      className="flex max-h-[85dvh] flex-col break-words"
      onChange={() => {
        if (error?.correctable) setError(undefined)
      }}
      onSubmit={async (event) => {
        event.preventDefault()
        if (pending || error) return
        const form = new FormData(event.currentTarget)
        const validation = options.validate?.(form)
        if (validation) {
          setError({ message: validation, correctable: true })
          return
        }
        setPending(true)
        try {
          close(options.save ? await options.save(form) : { status: "completed" })
        } catch (cause) {
          // handled-error-expected: only input validation can be retried against the same target.
          setError({
            message: errorMessage(cause, t("error_write")),
            correctable: cause instanceof ApiError && cause.status === 422 && cause.code === "validation_failed"
          })
          setPending(false)
        }
      }}
    >
      <header className="border-b border-border px-5 py-4">
        <h2 className="font-semibold">{options.title}</h2>
        {options.target && <p className="text-sm text-text-secondary">{options.target}</p>}
      </header>
      <div className="space-y-4 overflow-auto p-5 text-sm">{options.body}</div>
      {error && (
        <p role="alert" className="px-5 pb-3 text-danger">
          {error.message}
        </p>
      )}
      <footer className="flex justify-end gap-2 border-t border-border p-4">
        {options.save && (
          <Button type="button" variant="secondary" disabled={pending} onClick={() => close({ status: "cancelled" })}>
            {t("actions.cancel")}
          </Button>
        )}
        <Button type="submit" disabled={pending || !!error}>
          {options.submit ?? t("actions.close")}
        </Button>
      </footer>
    </form>
  )
}

// The shared contract owns discovery and confirmation. The owner retains its
// form until submission, Escape, or invalidation of the originating context.
export function actionDialog(signal: AbortSignal, options: Options): Promise<ActionResult> {
  signal.throwIfAborted()
  return new Promise((resolve) => {
    const dialog = document.createElement("dialog")
    dialog.className = "m-auto w-[min(42rem,94vw)] rounded-2xl bg-surface p-0 text-text-primary shadow-xl backdrop:bg-black/40 backdrop:backdrop-blur-sm"
    dialog.setAttribute("aria-label", options.title)
    document.body.append(dialog)
    const root = createRoot(dialog)
    function close(result: ActionResult) {
      if (!dialog.isConnected) return
      signal.removeEventListener("abort", cancel)
      dialog.remove()
      queueMicrotask(() => root.unmount())
      resolve(result)
    }
    function cancel() {
      close({ status: "cancelled" })
    }
    dialog.addEventListener("cancel", (event) => {
      if (dialog.querySelector('[aria-busy="true"]')) event.preventDefault()
      else cancel()
    })
    signal.addEventListener("abort", cancel, { once: true })
    root.render(<ActionForm options={options} close={close} />)
    dialog.showModal()
  })
}
