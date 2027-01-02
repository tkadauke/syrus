import { useEffect, useLayoutEffect, useRef, useState } from "react"
import { useQuery } from "@tanstack/react-query"
import { fetchBootstrap } from "../api/bootstrap"
import { Modal } from "../components/Modal"
import { Button, Input } from "../components/ui"
import { useT } from "../hooks/useT"
import { reportHandledError } from "../lib/handledErrorReporting"
import { useActionContext } from "./ActionScope"
import { ActionClient } from "./client"
import type { Choice, Row } from "./types"

type Props = { onOpenChange?: (open: boolean) => void }

export function RecoveryActions({ onOpenChange }: Props) {
  const context = useActionContext()
  return context ? <RecoveryLauncher onOpenChange={onOpenChange} key={context.snapshot().accessVersion} /> : null
}

function RecoveryLauncher({ onOpenChange }: Props) {
  const context = useActionContext()!
  const { data } = useQuery({ queryKey: ["bootstrap"], queryFn: fetchBootstrap, staleTime: Infinity })
  const { t } = useT("admin")
  const title = t("recovery.group")
  const discovery = useRef<AbortController | null>(null)
  const [returnTo, setReturnTo] = useState<Row>()
  const [incomplete, setIncomplete] = useState(false)
  const lookup = useRef<AbortController | null>(null)
  const [open, setOpen] = useState(false)
  const [client, setClient] = useState<ActionClient>()
  const [rows, setRows] = useState<Row[]>()
  const [picker, setPicker] = useState<Row>()
  const [choices, setChoices] = useState<Choice[]>()
  const [failed, setFailed] = useState(false)
  const [running, setRunning] = useState(false)

  function resetLookup() {
    lookup.current?.abort()
    setChoices(undefined)
  }

  function back() {
    setReturnTo(picker)
    resetLookup()
    setPicker(undefined)
  }

  function close() {
    discovery.current?.abort()
    setReturnTo(undefined)
    setIncomplete(false)
    setOpen(false)
    setRows(undefined)
    setPicker(undefined)
    resetLookup()
    setFailed(false)
    setRunning(false)
  }

  useLayoutEffect(() => {
    if (!open) return
    onOpenChange?.(true)
    return () => onOpenChange?.(false)
  }, [open, onOpenChange])

  useEffect(() => {
    const owner = new ActionClient(context, { stale: close })
    setClient(owner)
    close()
    return () => {
      discovery.current?.abort()
      lookup.current?.abort()
      owner.dispose()
    }
  }, [context])

  async function show() {
    if (!client) return
    discovery.current?.abort()
    const request = new AbortController()
    discovery.current = request
    setIncomplete(false)
    setRows(undefined)
    setOpen(true)
    const results = await client.search(title, request.signal, {
      include: (id) => id.endsWith(".recovery"),
      onIncomplete: () => setIncomplete(true)
    })
    if (request.signal.aborted) return
    setRows(results.filter((row) => row.group === title && row.flow === "protected"))
  }

  async function choose(row: Row, choice?: Choice) {
    if (row.target === "explicit" && !choice) {
      setPicker(row)
      return
    }
    const prepared = client?.prepare(row, undefined, choice)
    if (!prepared) return close()
    setRunning(true)
    try {
      await prepared.execute()
    } catch (error) {
      reportHandledError(error, { surface: "actions", operation: row.key, stage: "provider", recoverability: "retryable" })
      setRunning(false)
      setOpen(true)
      setFailed(true)
    }
  }

  if (!data?.current_user?.admin || !client) return null
  return (
    <>
      <Button type="button" variant="secondary" onClick={show}>
        {title}
      </Button>
      <Modal
        open={open && !running}
        label={title}
        onClose={picker ? back : () => client.invalidate()}
        className="max-h-[85dvh] w-full max-w-xl space-y-3 overflow-y-auto rounded-[var(--radius-panel)] bg-surface p-4 shadow-lg"
      >
        <div className="flex items-center justify-between gap-2">
          <h2 className="text-lg font-semibold">{title}</h2>
          <Button type="button" size="sm" variant="secondary" onClick={() => client.invalidate()}>
            {t("recovery.cancel")}
          </Button>
        </div>
        {incomplete && !picker && (
          <div className="flex flex-wrap items-center justify-between gap-2">
            <p role="alert">{t("recovery.discovery_failed")}</p>
            <Button type="button" variant="secondary" onClick={show}>
              {t("recovery.retry")}
            </Button>
          </div>
        )}
        {failed ? (
          <p role="alert">{t("recovery.unavailable")}</p>
        ) : picker ? (
          <form
            className="space-y-3"
            onSubmit={async (event) => {
              event.preventDefault()
              const query = String(new FormData(event.currentTarget).get("target")).trim()
              resetLookup()
              if (!query) return
              const request = new AbortController()
              lookup.current = request
              const matches = await client.lookup(picker, query, request.signal)
              if (!request.signal.aborted) setChoices(matches)
            }}
          >
            <div className="flex items-center gap-3">
              <Button type="button" size="sm" variant="secondary" onClick={back}>
                {t("recovery.back")}
              </Button>
              <h3 className="font-semibold">{picker.label}</h3>
            </div>
            <label className="block">
              {t("recovery.target_id")}
              <Input autoFocus required name="target" autoComplete="off" onChange={resetLookup} />
            </label>
            <Button type="submit">{t("recovery.lookup")}</Button>
            {choices?.length === 0 && <p role="alert">{t("recovery.unavailable")}</p>}
            <div className="flex flex-wrap gap-2">
              {choices?.map((choice) => (
                <Button key={choice.type + choice.id} type="button" variant="secondary" onClick={() => choose(picker, choice)}>
                  {choice.label}
                </Button>
              ))}
            </div>
          </form>
        ) : rows?.length === 0 ? (
          incomplete ? null : (
            <p role="alert">{t("recovery.empty")}</p>
          )
        ) : rows ? (
          <div className="divide-y divide-border text-sm text-text-primary">
            {rows.map((row) => (
              <button
                key={row.id}
                autoFocus={returnTo === row}
                type="button"
                disabled={!!row.disabled}
                onClick={() => choose(row)}
                className="flex w-full items-center gap-3 p-3 text-left hover:bg-surface-raised disabled:text-text-secondary"
              >
                <row.icon className="h-4 w-4 shrink-0" />
                <span>
                  {row.label}
                  {row.disabled && <span className="block text-xs">{row.disabled}</span>}
                </span>
              </button>
            ))}
          </div>
        ) : (
          <p role="status">{t("loading")}</p>
        )}
      </Modal>
    </>
  )
}
