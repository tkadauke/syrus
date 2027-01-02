import { useCallback, useEffect, useId, useLayoutEffect, useState } from "react"
import { useQueryClient, type QueryClient } from "@tanstack/react-query"
import { useActionContext, useActionPublisher } from "./ActionScope"
import type { Context, Target } from "./types"
import { Button } from "../components/Button"
import { Input } from "../components/Input"
import { Select } from "../components/Select"
import { NoticeToast } from "../components/NoticeToast"
import { Modal } from "../components/Modal"
import { useT } from "../hooks/useT"
import { reportHandledError } from "../lib/handledErrorReporting"
import { PersonalMenu, panelClass } from "./PersonalMenu"
import type { ColorTheme } from "../api/themes"

type Form = {
  title: string
  detail?: string
  field?: "name" | "email"
  initial?: string
  options?: { label: string; value: string; theme?: ColorTheme }[]
  select?: string
  order?: ColorTheme[]
}
type Values = { text: string; option: string; order: ColorTheme[] }
type Pending = Form & { finish(value?: Values): void }
const groups = { theme_editor: "theme", team_manager: "team", tag_manager: "tag", inbox: "notifications" }
type Props = {
  surface: keyof typeof groups
  currentName?: string
  current?: Target
  hideTrigger?: boolean
  editTheme?(theme: ColorTheme): void
  deletedTeam?(): void
}
type Owner = Props & {
  account: number
  client: QueryClient
  ask(form: Form, signal: AbortSignal): Promise<Values | undefined>
}

// Keep UI callbacks out of published identities. Multiple panels (including
// the bell and the mobile inbox) can coexist and unmount independently.
const owners = new Map<string, Owner>()
export function personalOwner(context: Context) {
  const owner = owners.get(context.focus?.id ?? "")
  if (owner?.surface === context.focus?.type && owner?.account === context.account) return owner
}

export function PersonalActions(props: Props) {
  const id = useId()
  const client = useQueryClient()
  const { t } = useT("common")
  const store = useActionContext()
  const account = store?.snapshot().account ?? 0
  const [completed, setCompleted] = useState<string>()
  const [open, setOpen] = useState(false)
  const close = useCallback(() => setOpen(false), [])
  const [pending, setPending] = useState<Pending>()
  useActionPublisher({ focus: { type: props.surface, id, revision: String(account) }, ...(props.current && { current: props.current }) })
  useEffect(() => {
    if (!account || props.surface !== "inbox") return
    // Fetch the module alongside the inbox. Discovery still runs through the
    // shared client with fresh account and permission checks on every open.
    void import("./providers/personal").catch((cause) => {
      reportHandledError(cause, { surface: "actions", operation: "discover", stage: "preload", recoverability: "retryable" })
    })
  }, [account, props.surface])
  useLayoutEffect(() => {
    owners.set(id, {
      ...props,
      account,
      client,
      ask(form, signal) {
        return new Promise((resolve) => {
          if (signal.aborted) return resolve(undefined)
          function cancel() {
            finish()
          }
          function finish(values?: Values) {
            signal.removeEventListener("abort", cancel)
            setPending(undefined)
            resolve(values)
          }
          signal.addEventListener("abort", cancel, { once: true })
          setPending({ ...form, finish })
        })
      }
    })
    return () => {
      owners.delete(id)
    }
  }, [account, client, id, props])
  return (
    <>
      {store && account > 0 && !props.hideTrigger && (
        <Button type="button" size="sm" variant="secondary" onClick={() => setOpen(true)}>
          {t("personal.actions")}
        </Button>
      )}
      {store && open && (
        <PersonalMenu store={store} group={t("personal." + groups[props.surface])} currentName={props.currentName} close={close} onCompleted={setCompleted} />
      )}
      {completed && <NoticeToast message={t("personal.completed", { action: completed })} onDismiss={() => setCompleted(undefined)} />}
      {pending && <PersonalForm {...pending} />}
    </>
  )
}

function PersonalForm({ title, detail, field, initial, options, select, order: original, finish }: Pending) {
  const { t } = useT("common")
  const [text, setText] = useState(initial ?? "")
  const [option, setOption] = useState(options?.[0]?.value ?? "")
  const [order, setOrder] = useState(original ?? [])
  const theme = options?.find((item) => item.value === option)?.theme
  function move(index: number, offset: number) {
    const next = [...order]
    next.splice(index + offset, 0, ...next.splice(index, 1))
    setOrder(next)
  }
  return (
    <Modal open onClose={() => finish()} label={title} className={panelClass}>
      <form
        className="space-y-4 text-sm text-text-primary"
        onSubmit={(event) => {
          event.preventDefault()
          finish({ text: text.trim(), option, order })
        }}
      >
        <h2 className="text-lg font-semibold">{title}</h2>
        {detail && <p className="break-words">{detail}</p>}
        {field && (
          <label className="block">
            {t("personal." + field)}
            <Input required type={field === "email" ? "email" : "text"} value={text} onChange={(event) => setText(event.target.value)} />
          </label>
        )}
        {options && (
          <label className="block">
            {select}
            <Select value={option} onChange={(event) => setOption(event.target.value)}>
              {options.map((item) => (
                <option key={item.value} value={item.value}>
                  {item.label}
                </option>
              ))}
            </Select>
          </label>
        )}
        {theme && (
          <div className="flex gap-2">
            {(["light", "dark"] as const).map((mode) => (
              <div
                key={mode}
                className="min-w-0 flex-1 break-words rounded border p-3"
                style={{ backgroundColor: theme.tokens[mode].surface, color: theme.tokens[mode]["text-primary"] }}
              >
                <span className="mr-2 inline-block size-3 rounded-full" style={{ backgroundColor: theme.tokens[mode].brand }} />
                {text || theme.name}
              </div>
            ))}
          </div>
        )}
        {order.map((item, index) => (
          <div key={item.id} className="flex items-center gap-2">
            <span className="min-w-0 flex-1 truncate">{item.name}</span>
            {[-1, 1].map((step) => (
              <Button
                key={step}
                type="button"
                variant="secondary"
                size="sm"
                disabled={!order[index + step]}
                aria-label={t(step < 0 ? "personal.up" : "personal.down", { name: item.name })}
                onClick={() => move(index, step)}
              >
                {step < 0 ? "↑" : "↓"}
              </Button>
            ))}
          </div>
        ))}
        <div className="flex justify-end gap-2">
          <Button variant="secondary" type="button" onClick={() => finish()}>
            {t("personal.back")}
          </Button>
          <Button type="submit" disabled={(!!field && !text.trim()) || (!!original && original.every((item, index) => order[index] === item))}>
            {t("personal.apply")}
          </Button>
        </div>
      </form>
    </Modal>
  )
}
