import { uploadChatAttachment } from "../../api/chats"
import type { ChatComposeAttachment } from "./composeTypes"
import { setDraftAttachments } from "./attachmentDraftStore"
import { CHAT_ATTACHMENT_MAX_BYTES, CHAT_ATTACHMENT_MAX_COUNT, CHAT_ATTACHMENT_TOTAL_MAX_BYTES, chatAttachmentTypeAllowed } from "./constants"

type NativeIntakeItem = {
  id: string
  kind: "text" | "url" | "file" | "walkthrough"
  name?: string
  mimeType?: string
  size: number
  value?: string
  chatPath?: string
}

export type NativeCaptureSource = "camera" | "photos" | "files" | "scan" | "screencast"
export type NativeIntakeError = "policy" | "read"
export type NativeWalkthroughIntakeResult = "accepted" | "retry" | "rejected"

type NativeIntakeHandler = {
  postMessage: (request: {
    action: "list" | "read" | "readChunk" | "acknowledge" | "capture" | "stopScreencast" | "cancelScreencast"
    id?: string
    source?: NativeCaptureSource
    chatPath?: string
    offset?: number
    length?: number
  }) => Promise<unknown>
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

export function nativeCaptureAvailable(): boolean {
  return handler() != null
}

export async function requestNativeCapture(source: NativeCaptureSource): Promise<"selected" | "cancelled"> {
  const bridge = handler()
  if (!bridge) return "cancelled"
  const response = (await bridge.postMessage({ action: "capture", source, chatPath: window.location.pathname })) as { status?: string }
  return response?.status === "selected" ? "selected" : "cancelled"
}

export async function finishNativeScreencast(discard = false): Promise<void> {
  await handler()?.postMessage({ action: discard ? "cancelScreencast" : "stopScreencast" })
}

export async function acknowledgeNativeIntake(id: string): Promise<void> {
  await handler()?.postMessage({ action: "acknowledge", id })
  imported.delete(id)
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

function fileBatchAllowed(items: NativeIntakeItem[], existingAttachments: ChatComposeAttachment[]): boolean {
  const files = items.filter((item) => item.kind === "file" && belongsToCurrentChat(item) && !imported.has(item.id) && !importsInFlight.has(item.id))
  if (existingAttachments.length + files.length > CHAT_ATTACHMENT_MAX_COUNT) return false

  const existingBytes = existingAttachments.reduce((sum, attachment) => sum + attachment.size, 0)
  const incomingBytes = files.reduce((sum, item) => sum + item.size, 0)
  if (existingBytes + incomingBytes > CHAT_ATTACHMENT_TOTAL_MAX_BYTES) return false

  return files.every((item) => {
    const name = item.name || "attachment"
    const mimeType = item.mimeType || "application/octet-stream"
    return item.size <= CHAT_ATTACHMENT_MAX_BYTES && chatAttachmentTypeAllowed(name, mimeType)
  })
}

export async function importNativeIntake(
  chatId: string,
  existingAttachments: ChatComposeAttachment[],
  onText: (value: string) => void,
  onAttachment: (attachment: ChatComposeAttachment) => void,
  onError: (error: NativeIntakeError) => void,
  onWalkthrough?: (file: File, nativeIntakeId: string) => Promise<NativeWalkthroughIntakeResult>
): Promise<void> {
  const bridge = handler()
  if (!bridge) return

  let items: NativeIntakeItem[]
  try {
    const response = await bridge.postMessage({ action: "list" })
    items = Array.isArray(response) ? (response as NativeIntakeItem[]) : []
  } catch {
    // handled-error-expected: native bridge/storage failures are surfaced in the composer.
    onError("read")
    return
  }

  if (!fileBatchAllowed(items, existingAttachments)) {
    onError("policy")
    return
  }

  const pendingAttachments = [...existingAttachments]
  for (const item of items) {
    if (!belongsToCurrentChat(item)) continue
    if (imported.has(item.id)) {
      if (item.kind === "walkthrough") continue
      try {
        await bridge.postMessage({ action: "acknowledge", id: item.id })
      } catch {
        // handled-error-expected: leave the native item staged and surface the retryable failure.
        onError("read")
      }
      continue
    }
    if (importsInFlight.has(item.id)) continue
    importsInFlight.add(item.id)
    try {
      if (item.kind === "text" || item.kind === "url") {
        if (item.value) onText(item.value)
      } else if (item.kind === "walkthrough") {
        if (!onWalkthrough) continue
        const parts: ArrayBuffer[] = []
        const chunkSize = 1024 * 1024
        for (let offset = 0; offset < item.size; offset += chunkSize) {
          const encoded = await bridge.postMessage({ action: "readChunk", id: item.id, offset, length: Math.min(chunkSize, item.size - offset) })
          if (typeof encoded !== "string") throw new Error("missing intake data")
          parts.push(decodeBase64(encoded))
        }
        const result = await onWalkthrough(new File(parts, item.name || "Syrus Walkthrough.mov", { type: item.mimeType || "video/quicktime" }), item.id)
        if (result === "accepted") imported.add(item.id)
        if (result === "rejected") await bridge.postMessage({ action: "acknowledge", id: item.id })
        continue
      } else {
        const name = item.name || "attachment"
        const mimeType = item.mimeType || "application/octet-stream"
        const encoded = await bridge.postMessage({ action: "read", id: item.id })
        if (typeof encoded !== "string") throw new Error("missing intake data")
        const uploaded = await uploadChatAttachment(chatId, new File([decodeBase64(encoded)], name, { type: mimeType }))
        const attachment = { id: uploaded.id, name: uploaded.name, mimeType: uploaded.mime_type, size: uploaded.size, url: uploaded.url }
        pendingAttachments.push(attachment)
        // Persist before acknowledging native staging. If WKWebView reloads
        // after the upload, the composer restores the reference and does not
        // upload the same bytes a second time.
        setDraftAttachments(chatId, pendingAttachments)
        onAttachment(attachment)
      }
      imported.add(item.id)
      await bridge.postMessage({ action: "acknowledge", id: item.id })
    } catch {
      // handled-error-expected: uploads remain staged and the composer shows its attachment error.
      onError("read")
    } finally {
      importsInFlight.delete(item.id)
    }
  }
}

export function __resetNativeIntakeForTests(): void {
  importsInFlight.clear()
  imported.clear()
}
