import { QueryClientProvider } from "@tanstack/react-query"
import { useState, type ReactNode } from "react"
import { createRoot } from "react-dom/client"
import { Button } from "../../components/Button"
import { Checkbox } from "../../components/Checkbox"
import { Modal } from "../../components/Modal"
import { Textarea } from "../../components/Textarea"
import { createQueryClient } from "../../queryClient"
import { copy } from "../providers/review"

type Finish = (value?: string) => void

export function dialog(signal: AbortSignal, render: (finish: Finish) => ReactNode) {
  signal.throwIfAborted()
  return new Promise<string | undefined>((resolve) => {
    const root = createRoot(document.createElement("div"))
    const client = createQueryClient()
    const cancel = () => finish()
    function finish(value?: string) {
      signal.removeEventListener("abort", cancel)
      root.unmount()
      client.clear()
      resolve(value)
    }
    signal.addEventListener("abort", cancel, { once: true })
    root.render(<QueryClientProvider client={client}>{render(finish)}</QueryClientProvider>)
  })
}

export type Panel = {
  title: string
  description: string
  text?: string
  field?: string
  acknowledgement?: string
  choices?: readonly string[]
  danger?: boolean
  content?: ReactNode
  readOnly?: boolean
}

export function ReviewDialog({ panel, finish }: { panel: Panel; finish: Finish }) {
  const [acknowledged, setAcknowledged] = useState(false)
  const [value, setValue] = useState(panel.text ?? "")
  return (
    <Modal
      open
      label={panel.title}
      onClose={() => finish()}
      className="max-h-[85dvh] w-full max-w-2xl overflow-y-auto rounded-[var(--radius-panel)] bg-surface p-5 shadow-lg"
    >
      <div className="space-y-4 text-sm wrap-anywhere">
        <h2 className="text-lg font-semibold">{panel.title}</h2>
        <p className="whitespace-pre-wrap">{panel.description}</p>
        {panel.content}
        {panel.acknowledgement && <Checkbox label={panel.acknowledgement} checked={acknowledged} onChange={(event) => setAcknowledged(event.target.checked)} />}
        {panel.field && (
          <label className="block">
            {panel.field}
            <Textarea required value={value} onChange={(e) => setValue(e.target.value)} />
          </label>
        )}
        <div className="flex flex-wrap justify-end gap-2">
          <Button variant="secondary" onClick={() => finish()}>
            {copy("back")}
          </Button>
          {panel.choices?.map((choice) => (
            <Button key={choice} onClick={() => finish(choice)}>
              {copy(choice)}
            </Button>
          ))}
          {!panel.choices && !panel.readOnly && (
            <Button
              variant={panel.danger ? "danger" : "primary"}
              disabled={(!!panel.field && !value.trim()) || (!!panel.acknowledgement && !acknowledged)}
              onClick={() => finish(value.trim())}
            >
              {panel.title}
            </Button>
          )}
        </div>
      </div>
    </Modal>
  )
}
