import { useEffect, useRef, useState } from "react"
import { useQuery } from "@tanstack/react-query"
import { fetchBootstrap } from "../api/bootstrap"
import { Modal } from "../components/Modal"
import { Button, Input } from "../components/ui"
import { useT } from "../hooks/useT"
import { reportHandledError } from "../lib/handledErrorReporting"
import { useActionContext } from "./ActionScope"
import { ActionClient } from "./client"
import type { Choice, Row } from "./types"

export function RecoveryActions() {
  const context = useActionContext()
  return context ? <RecoveryLauncher key={context.snapshot().accessVersion} /> : null
}

function RecoveryLauncher() {
  const context = useActionContext()!
  const { data } = useQuery({ queryKey: ["bootstrap"], queryFn: fetchBootstrap, staleTime: Infinity })
  const { t } = useT("admin")
  const title = t("recovery.group")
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

  function close() {
    setOpen(false)
    setRows(undefined)
    setPicker(undefined)
    resetLookup()
    setFailed(false)
    setRunning(false)
  }

  useEffect(() => {
    const owner = new ActionClient(context, { stale: close })
    setClient(owner)
    close()
    return () => owner.dispose()
  }, [context])

  async function show() {
    if (!client) return
    setRows(undefined)
    setOpen(true)
    const results = await client.search(title, new AbortController().signal)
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
        onClose={() => client.invalidate()}
        className="max-h-[85dvh] w-full max-w-xl space-y-3 overflow-y-auto rounded-[var(--radius-panel)] bg-surface p-4 shadow-lg"
      >
        <div className="flex items-center justify-between gap-2">
          <h2 className="text-lg font-semibold">{title}</h2>
          <Button type="button" size="sm" variant="secondary" onClick={() => client.invalidate()}>
            {t("recovery.cancel")}
          </Button>
        </div>
        {failed || rows?.length === 0 ? (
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
            <h3 className="font-semibold">{picker.label}</h3>
            <label className="block">
              {t("recovery.target_id")}
              <Input required name="target" autoComplete="off" onChange={resetLookup} />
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
        ) : rows ? (
          <div className="divide-y divide-border text-sm text-text-primary">
            {rows.map((row) => (
              <button
                key={row.id}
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
