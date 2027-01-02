import { reportHandledError } from "@app/lib/handledErrorReporting"
import { useState } from "react"
import type { Terminal } from "xterm"
import { Button } from "@app/components/Button"
import { Input } from "@app/components/Input"
import { Modal } from "@app/components/Modal"
import { useT } from "@app/hooks/useT"
import { changeSession } from "../api/terminal"
import type { TerminalSessionRecord } from "../api/terminal"

// Walk cells so wide characters and wrapped lines use xterm coordinates.
export function findText(terminal: Terminal, query: string) {
  const buffer = terminal.buffer.active
  let line = ""
  let cells: number[] = []
  for (let y = 0; y < buffer.length; y++) {
    const row = buffer.getLine(y)
    if (!row) continue
    if (!row.isWrapped) {
      line = ""
      cells = []
    }
    for (let x = 0; x < row.length; x++) {
      const cell = row.getCell(x)
      if (!cell?.getWidth()) continue
      const text = cell.getChars() || " "
      line += text
      for (let i = 0; i < text.length; i++) cells.push(y * terminal.cols + x)
    }
    const index = line.indexOf(query)
    if (index < 0) continue
    const start = cells[index]
    const last = cells[index + query.length - 1]
    const firstRow = Math.floor(start / terminal.cols)
    terminal.scrollToLine(firstRow)
    terminal.select(start % terminal.cols, firstRow, last - start + (row.getCell(last % terminal.cols)?.getWidth() || 1))
    return true
  }
  return false
}

export function TerminalForm({
  kind,
  session,
  terminal,
  account,
  close,
  refresh
}: {
  kind: "rename" | "find"
  session: TerminalSessionRecord
  terminal?: Terminal
  account: number
  close: () => void
  refresh: () => Promise<void>
}) {
  const { t } = useT("terminal")
  const [value, setValue] = useState(kind === "rename" ? session.name : "")
  const [pending, setPending] = useState(false)
  const [error, setError] = useState("")
  async function submit() {
    if (kind === "find") {
      if (terminal && findText(terminal, value)) close()
      else setError(t("no_match"))
      return
    }
    if (!session.revision || pending) return
    setPending(true)
    try {
      await changeSession("rename", account, String(session.id), session.revision, value.trim())
      close()
    } catch (error) {
      reportHandledError(error, { surface: "terminal", operation: "rename", stage: "submit", recoverability: "retryable" })
      setError(t("rename_failed"))
      setPending(false)
    } finally {
      await refresh()
    }
  }
  return (
    <Modal open onClose={close} label={t(kind)}>
      <form
        className="space-y-4 text-text-primary"
        onSubmit={(event) => {
          event.preventDefault()
          void submit()
        }}
      >
        <h2 className="font-semibold">
          {t(kind)} · {session.name}
        </h2>
        <Input aria-label={t(kind)} value={value} onChange={(event) => setValue(event.target.value)} maxLength={kind === "rename" ? 120 : 256} />
        {error && (
          <p role="alert" className="text-danger">
            {error}
          </p>
        )}
        <div className="flex justify-end gap-2">
          <Button type="button" variant="secondary" onClick={close}>
            {t("cancel")}
          </Button>
          <Button type="submit" disabled={pending || !value.trim() || (kind === "rename" && value.trim() === session.name)}>
            {t(kind)}
          </Button>
        </div>
      </form>
    </Modal>
  )
}
