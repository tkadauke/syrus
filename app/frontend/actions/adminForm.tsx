import { createRoot } from "react-dom/client"
import { Checkbox } from "../components/Checkbox"
import { Modal } from "../components/Modal"
import { Button, Input, Select, Textarea } from "../components/ui"
import i18n from "../i18n"

export const copy = (key: string) => i18n.t("admin:operations." + key)

type Field = { name: string; options?: string[]; type?: "email" | "text" | "textarea"; optional?: boolean }
type Options = { key: string; detail?: string; acknowledgement?: string; fields?: Field[]; destructive?: boolean }

// The action contract transports data only. Keep the form and its lifetime
// with the owner, including when the host retires a pending invocation.
export function adminForm(signal: AbortSignal, { key, detail, acknowledgement, fields = [], destructive }: Options) {
  return new Promise<Record<string, string> | undefined>((resolve) => {
    if (signal.aborted) return resolve(undefined)
    const root = createRoot(document.createElement("div"))
    const cancel = () => finish()
    function finish(values?: Record<string, string>) {
      signal.removeEventListener("abort", cancel)
      root.unmount()
      resolve(values)
    }
    signal.addEventListener("abort", cancel, { once: true })
    root.render(
      <Modal
        open
        label={copy(key)}
        onClose={cancel}
        className="max-h-[90dvh] w-full max-w-xl overflow-auto rounded-[var(--radius-panel)] bg-surface p-6 shadow-[var(--shadow-panel)]"
      >
        <form
          className="space-y-4 text-text-primary"
          onSubmit={(event) => {
            event.preventDefault()
            const data = new FormData(event.currentTarget)
            const values = Object.fromEntries(fields.map(({ name }) => [name, String(data.get(name) ?? "").trim()]))
            if (fields.every(({ name, optional }) => optional || values[name])) finish(values)
          }}
        >
          <h2 className="text-lg font-semibold">{copy(key)}</h2>
          {detail && <p className="whitespace-pre-wrap wrap-anywhere text-sm">{detail}</p>}
          {fields.map(({ name, type, options, optional }) => (
            <label key={name} className="block space-y-1 text-sm">
              <span>{copy(name)}</span>
              {options ? (
                <Select required name={name}>
                  {options.map((value) => (
                    <option key={value}>{value}</option>
                  ))}
                </Select>
              ) : type === "textarea" ? (
                <Textarea name={name} required={!optional} />
              ) : (
                <Input name={name} type={type ?? "text"} required={!optional} pattern={type ? undefined : ".*\\S.*"} />
              )}
            </label>
          ))}
          {acknowledgement && <Checkbox required label={acknowledgement} />}
          <div className="flex flex-wrap justify-end gap-2">
            <Button type="button" variant="secondary" onClick={cancel}>
              {i18n.t("common:cancel")}
            </Button>
            <Button type="submit" variant={destructive ? "danger" : "primary"}>
              {copy(key)}
            </Button>
          </div>
        </form>
      </Modal>
    )
  })
}
