import { uploadChatAttachment } from "../../api/chats"
import type { ChatComposeAttachment } from "./composeTypes"
import { CHAT_ATTACHMENT_MAX_BYTES, chatAttachmentTypeAllowed } from "./constants"

type NativeIntakeItem = {
  id: string
  kind: "text" | "url" | "file"
  name?: string
  mimeType?: string
  size: number
  value?: string
  chatPath?: string
}

type NativeIntakeHandler = {
  postMessage: (request: { action: "list" | "read" | "acknowledge"; id?: string }) => Promise<unknown>
}

declare global {
  interface Window {
    webkit?: { messageHandlers?: { syrusIntake?: NativeIntakeHandler } }
  }
}

const importsInFlight = new Set<string>()
const imported = new Set<string>()

function handler(): NativeIntakeHandler | undefined {
  return window.webkit?.messageHandlers?.syrusIntake
}

function decodeBase64(value: string): ArrayBuffer {
  const binary = window.atob(value)
  const bytes = new Uint8Array(binary.length)
  for (let index = 0; index < binary.length; index += 1) bytes[index] = binary.charCodeAt(index)
  return bytes.buffer
}

function belongsToCurrentChat(item: NativeIntakeItem): boolean {
  if (!item.chatPath) return true
  const expected = item.chatPath.replace(/\/$/, "")
  return window.location.pathname.replace(/\/$/, "") === expected
}

export async function importNativeIntake(
  chatId: string,
  onText: (value: string) => void,
  onAttachment: (attachment: ChatComposeAttachment) => void,
  onError: () => void
): Promise<void> {
  const bridge = handler()
  if (!bridge) return

  let items: NativeIntakeItem[]
  try {
    const response = await bridge.postMessage({ action: "list" })
    items = Array.isArray(response) ? (response as NativeIntakeItem[]) : []
  } catch {
    // handled-error-expected: native bridge/storage failures are surfaced in the composer.
    onError()
    return
  }

  for (const item of items) {
    if (!belongsToCurrentChat(item)) continue
    if (imported.has(item.id)) {
      try {
        await bridge.postMessage({ action: "acknowledge", id: item.id })
      } catch {
        // handled-error-expected: leave the native item staged and surface the retryable failure.
        onError()
      }
      continue
    }
    if (importsInFlight.has(item.id)) continue
    importsInFlight.add(item.id)
    try {
      if (item.kind === "text" || item.kind === "url") {
        if (item.value) onText(item.value)
      } else {
        const name = item.name || "attachment"
        const mimeType = item.mimeType || "application/octet-stream"
        if (item.size > CHAT_ATTACHMENT_MAX_BYTES || !chatAttachmentTypeAllowed(name, mimeType)) throw new Error("unsupported intake")
        const encoded = await bridge.postMessage({ action: "read", id: item.id })
        if (typeof encoded !== "string") throw new Error("missing intake data")
        const uploaded = await uploadChatAttachment(chatId, new File([decodeBase64(encoded)], name, { type: mimeType }))
        onAttachment({ id: uploaded.id, name: uploaded.name, mimeType: uploaded.mime_type, size: uploaded.size, url: uploaded.url })
      }
      imported.add(item.id)
      await bridge.postMessage({ action: "acknowledge", id: item.id })
    } catch {
      // handled-error-expected: uploads remain staged and the composer shows its attachment error.
      onError()
    } finally {
      importsInFlight.delete(item.id)
    }
  }
}

export function __resetNativeIntakeForTests(): void {
  importsInFlight.clear()
  imported.clear()
}
