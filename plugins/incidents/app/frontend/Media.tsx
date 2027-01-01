import { useState, type DragEvent, type ClipboardEvent } from "react"
import { Input } from "@app/components/Input"
import { Button } from "@app/components/Button"
import { useT } from "@app/hooks/useT"

export type Attachment = { id: number; filename: string; content_type: string; byte_size: number }

export function useAttachment() {
  const { t } = useT("incidents")
  const [selection, select] = useState<{ file: File; key: string }>()
  const [invalid, setInvalid] = useState(false)
  function choose(files?: FileList | null) {
    const file = files?.[0]
    const valid = file && files?.length === 1 && file.size > 0 && file.size <= 20 * 1024 * 1024
    setInvalid(!!files?.length && !valid)
    select(valid ? { file, key: crypto.randomUUID() } : undefined)
  }
  function form(body: string, parent?: number) {
    if (!selection) return
    const data = new FormData()
    data.set("body", body)
    data.set("payload", selection.file)
    data.set("idempotency_key", selection.key)
    if (parent) data.set("parent_id", String(parent))
    return data
  }
  const handlers = {
    onDragOver: (event: DragEvent) => event.preventDefault(),
    onDrop: (event: DragEvent) => {
      event.preventDefault()
      choose(event.dataTransfer.files)
    },
    onPaste: (event: ClipboardEvent) => {
      if (!event.clipboardData.files?.length) return
      event.preventDefault()
      choose(event.clipboardData.files)
    }
  }
  const picker = (
    <div className="min-w-0 text-sm [overflow-wrap:anywhere]">
      <label
        title={t("pickFile")}
        className={selection ? "hidden" : "relative inline-flex cursor-pointer items-center gap-2 text-brand focus-within:underline"}
      >
        <span className="sr-only">{t("pickFile")}</span>
        {t("attachFile")}
        <Input
          type="file"
          className="absolute inset-0 cursor-pointer opacity-0"
          accept=".png,.jpg,.jpeg,.webp,.mp4,.webm,.txt,.log,.json,.csv,.pdf"
          onChange={(event) => {
            choose(event.target.files)
            event.target.value = ""
          }}
        />
      </label>
      {invalid && <p role="alert">{t("uploadFailed")}</p>}
      {selection && (
        <div className="mt-2 flex flex-wrap items-center gap-2">
          <span className="min-w-0">{selection.file.name}</span>
          <Button variant="secondary" onClick={() => choose()}>
            {t("removeFile")}
          </Button>
        </div>
      )}
    </div>
  )
  return { handlers, picker, form, invalid, selected: !!selection, reset: () => choose() }
}

export function FilePreview({ file, endpoint }: { file: Attachment; endpoint: string }) {
  const { t } = useT("incidents")
  const url = endpoint + "/" + file.id
  const preview = url + "?preview=1"
  return (
    <div className="min-w-0 space-y-2 [overflow-wrap:anywhere]">
      {file.content_type.startsWith("image/") && <img className="max-h-60 w-full object-contain" loading="lazy" alt={file.filename} src={preview} />}
      {file.content_type.startsWith("video/") && (
        <video className="max-h-60 w-full" controls playsInline preload="none" aria-label={file.filename} src={preview} />
      )}
      <a className="text-brand hover:underline" href={url} download>
        {t("downloadFile", { name: file.filename })}
      </a>
      <span className="ml-2 text-xs text-text-secondary">{t("fileSizeKiB", { size: Math.ceil(file.byte_size / 1024) })}</span>
    </div>
  )
}
