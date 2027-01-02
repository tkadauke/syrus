import type { ReactNode } from "react"
import { useNavigate } from "react-router-dom"
import type { ChatAttachmentRef } from "../api/chats"
import { CHAT_ATTACHMENT_MAX_BYTES, chatAttachmentTypeAllowed, isChatRasterImage } from "../routes/chat/constants"
import { actionLabel, useChatTarget } from "./chatTargets"
import { newChatDraft } from "./newChatDraft"

async function png(blob: Blob) {
  if (blob.type === "image/png") return blob
  const image = await createImageBitmap(blob)
  try {
    const canvas = document.createElement("canvas")
    canvas.width = image.width
    canvas.height = image.height
    const context = canvas.getContext("2d")
    if (!context) throw new Error(actionLabel("unsupported"))
    context.drawImage(image, 0, 0)
    return await new Promise<Blob>((resolve, reject) =>
      canvas.toBlob((value) => (value ? resolve(value) : reject(new Error(actionLabel("unsupported")))), "image/png")
    )
  } finally {
    image.close()
  }
}

export function useAttachmentActions(file: ChatAttachmentRef, preview?: () => void) {
  const navigate = useNavigate()
  const { url, name, mime_type: mime, size } = file
  const safe = url && new URL(url, location.href).origin === location.origin
  async function read(signal: AbortSignal) {
    const response = await fetch(url, { signal, mode: "same-origin" })
    if (!response.ok) throw new Error(actionLabel("unavailable"))
    return response.blob()
  }
  return useChatTarget("focus", "attachment", safe ? String(file.id ?? "file") : "", JSON.stringify(file), {
    download: {
      run: () => {
        const link = document.createElement("a")
        link.href = url
        link.download = name
        link.click()
      }
    },
    filename: name ? { run: () => navigator.clipboard.writeText(name) } : undefined,
    image: isChatRasterImage(mime)
      ? {
          disabled: typeof ClipboardItem === "undefined" || !navigator.clipboard?.write ? actionLabel("unsupported") : undefined,
          run: async ({ signal }) => navigator.clipboard.write([new ClipboardItem({ "image/png": read(signal).then(png) })])
        }
      : undefined,
    preview: preview ? { run: preview } : undefined,
    reuse:
      name && chatAttachmentTypeAllowed(name, mime)
        ? {
            disabled: size && size > CHAT_ATTACHMENT_MAX_BYTES ? actionLabel("tooLarge") : undefined,
            run: async (request) => {
              const blob = await read(request.signal)
              if (blob.size > CHAT_ATTACHMENT_MAX_BYTES) throw new Error(actionLabel("tooLarge"))
              return newChatDraft(navigate, request, new File([blob], name, { type: mime }))
            }
          }
        : undefined
  })
}

export function AttachmentTarget({ file, preview, children }: { file: ChatAttachmentRef; preview?: () => void; children: ReactNode }) {
  const props = useAttachmentActions(file, preview)
  return (
    <span className="contents" {...props} tabIndex={-1}>
      {children}
    </span>
  )
}
