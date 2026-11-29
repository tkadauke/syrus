import { beforeEach, describe, expect, it, vi } from "vitest"
import { uploadChatAttachment } from "../../api/chats"
import { __resetNativeIntakeForTests, finishNativeScreencast, importNativeIntake, nativeCaptureAvailable, requestNativeCapture } from "./nativeIntake"
import { __dropDraftAttachmentMemoryForTests, __resetDraftAttachmentsForTests, getDraftAttachments } from "./attachmentDraftStore"

vi.mock("../../api/chats", () => ({ uploadChatAttachment: vi.fn() }))

const upload = vi.mocked(uploadChatAttachment)

describe("native chat intake", () => {
  beforeEach(() => {
    __resetNativeIntakeForTests()
    __resetDraftAttachmentsForTests()
    delete window.webkit
    window.history.replaceState({}, "", "/chats/7")
    upload.mockReset()
  })

  it("is an ordinary-browser no-op", async () => {
    const onText = vi.fn()
    await importNativeIntake("7", [], onText, vi.fn(), vi.fn())
    expect(onText).not.toHaveBeenCalled()
  })

  it("imports text and acknowledges it once", async () => {
    const postMessage = vi
      .fn()
      .mockResolvedValueOnce([{ id: "one", kind: "text", value: "shared text", size: 11 }])
      .mockResolvedValueOnce(true)
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    const onText = vi.fn()
    await importNativeIntake("7", [], onText, vi.fn(), vi.fn())
    expect(onText).toHaveBeenCalledWith("shared text")
    expect(postMessage).toHaveBeenLastCalledWith({ action: "acknowledge", id: "one" })
  })

  it("keeps an interrupted file staged for a later retry", async () => {
    const item = { id: "file-one", kind: "file", name: "notes.txt", mimeType: "text/plain", size: 5 }
    const postMessage = vi.fn().mockResolvedValueOnce([item]).mockResolvedValueOnce(btoa("hello"))
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    upload.mockRejectedValueOnce(new Error("offline"))
    const onError = vi.fn()
    await importNativeIntake("7", [], vi.fn(), vi.fn(), onError)
    expect(onError).toHaveBeenCalled()
    expect(postMessage).not.toHaveBeenCalledWith({ action: "acknowledge", id: "file-one" })
  })

  it("ignores intake addressed to a different chat", async () => {
    const postMessage = vi.fn().mockResolvedValue([{ id: "other", kind: "text", value: "no", size: 2, chatPath: "/chats/8" }])
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    const onText = vi.fn()
    await importNativeIntake("7", [], onText, vi.fn(), vi.fn())
    expect(onText).not.toHaveBeenCalled()
    expect(postMessage).toHaveBeenCalledTimes(1)
  })

  it("feature-detects capture and passes the current chat to the native picker", async () => {
    const postMessage = vi.fn().mockResolvedValue({ status: "selected", count: 1 })
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    expect(nativeCaptureAvailable()).toBe(true)
    await expect(requestNativeCapture("scan")).resolves.toBe("selected")
    expect(postMessage).toHaveBeenCalledWith({ action: "capture", source: "scan", chatPath: "/chats/7" })
  })

  it("treats native picker cancellation as a no-op", async () => {
    const postMessage = vi.fn().mockResolvedValue({ status: "cancelled" })
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    await expect(requestNativeCapture("photos")).resolves.toBe("cancelled")
    expect(upload).not.toHaveBeenCalled()
  })

  it("routes native stop and discard controls through the intake bridge", async () => {
    const postMessage = vi.fn().mockResolvedValue(true)
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    await finishNativeScreencast()
    await finishNativeScreencast(true)
    expect(postMessage).toHaveBeenNthCalledWith(1, { action: "stopScreencast" })
    expect(postMessage).toHaveBeenNthCalledWith(2, { action: "cancelScreencast" })
  })

  it("inserts an uploaded native file into the draft callback", async () => {
    const item = { id: "photo-one", kind: "file", name: "Photo.jpg", mimeType: "image/jpeg", size: 5 }
    const postMessage = vi.fn().mockResolvedValueOnce([item]).mockResolvedValueOnce(btoa("photo")).mockResolvedValueOnce(true)
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    upload.mockResolvedValue({ id: 9, name: "Photo.jpg", mime_type: "image/jpeg", size: 5, url: "/photo" })
    const onAttachment = vi.fn()
    await importNativeIntake("7", [], vi.fn(), onAttachment, vi.fn())
    expect(onAttachment).toHaveBeenCalledWith({ id: 9, name: "Photo.jpg", mimeType: "image/jpeg", size: 5, url: "/photo" })
    expect(postMessage).toHaveBeenLastCalledWith({ action: "acknowledge", id: "photo-one" })
    __dropDraftAttachmentMemoryForTests()
    expect(getDraftAttachments("7")).toEqual([{ id: 9, name: "Photo.jpg", mimeType: "image/jpeg", size: 5, url: "/photo" }])
  })

  it("hands a native screencast to walkthrough intake in bounded chunks without acknowledging it", async () => {
    const item = { id: "movie-one", kind: "walkthrough", name: "Walkthrough.mov", mimeType: "video/quicktime", size: 5 }
    const postMessage = vi.fn().mockResolvedValueOnce([item]).mockResolvedValueOnce(btoa("movie"))
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    const onWalkthrough = vi.fn().mockResolvedValue("accepted")

    await importNativeIntake("7", [], vi.fn(), vi.fn(), vi.fn(), onWalkthrough)

    expect(postMessage).toHaveBeenNthCalledWith(2, { action: "readChunk", id: "movie-one", offset: 0, length: 5 })
    expect(onWalkthrough).toHaveBeenCalledWith(expect.objectContaining({ name: "Walkthrough.mov", size: 5, type: "video/quicktime" }), "movie-one")
    expect(postMessage).not.toHaveBeenCalledWith({ action: "acknowledge", id: "movie-one" })
  })

  it("acknowledges a permanently rejected native screencast", async () => {
    const item = { id: "movie-one", kind: "walkthrough", name: "Walkthrough.mov", mimeType: "video/quicktime", size: 5 }
    const postMessage = vi.fn().mockResolvedValueOnce([item]).mockResolvedValueOnce(btoa("movie")).mockResolvedValueOnce(true)
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }

    await importNativeIntake("7", [], vi.fn(), vi.fn(), vi.fn(), vi.fn().mockResolvedValue("rejected"))

    expect(postMessage).toHaveBeenLastCalledWith({ action: "acknowledge", id: "movie-one" })
  })

  it("keeps a retryable native screencast staged", async () => {
    const item = { id: "movie-one", kind: "walkthrough", name: "Walkthrough.mov", mimeType: "video/quicktime", size: 5 }
    const postMessage = vi.fn().mockResolvedValueOnce([item]).mockResolvedValueOnce(btoa("movie"))
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }

    await importNativeIntake("7", [], vi.fn(), vi.fn(), vi.fn(), vi.fn().mockResolvedValue("retry"))

    expect(postMessage).not.toHaveBeenCalledWith({ action: "acknowledge", id: "movie-one" })
  })

  it("rejects an over-count batch before uploading any files", async () => {
    const items = [
      { id: "photo-one", kind: "file", name: "Photo-1.jpg", mimeType: "image/jpeg", size: 5 },
      { id: "photo-two", kind: "file", name: "Photo-2.jpg", mimeType: "image/jpeg", size: 5 }
    ]
    const existing = Array.from({ length: 9 }, (_, index) => ({
      id: index,
      name: `existing-${index}.txt`,
      mimeType: "text/plain",
      size: 1,
      url: `/existing-${index}`
    }))
    const postMessage = vi.fn().mockResolvedValueOnce(items)
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    const onError = vi.fn()

    await importNativeIntake("7", existing, vi.fn(), vi.fn(), onError)

    expect(onError).toHaveBeenCalledWith("policy")
    expect(upload).not.toHaveBeenCalled()
    expect(postMessage).toHaveBeenCalledTimes(1)
  })

  it("rejects an over-total-size batch before uploading any files", async () => {
    const items = [
      { id: "photo-one", kind: "file", name: "Photo-1.jpg", mimeType: "image/jpeg", size: 2 * 1024 * 1024 },
      { id: "photo-two", kind: "file", name: "Photo-2.jpg", mimeType: "image/jpeg", size: 2 * 1024 * 1024 }
    ]
    const existing = Array.from({ length: 4 }, (_, index) => ({
      id: index,
      name: `existing-${index}.zip`,
      mimeType: "application/zip",
      size: 4.5 * 1024 * 1024,
      url: `/existing-${index}`
    }))
    const postMessage = vi.fn().mockResolvedValueOnce(items)
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    const onError = vi.fn()

    await importNativeIntake("7", existing, vi.fn(), vi.fn(), onError)

    expect(onError).toHaveBeenCalledWith("policy")
    expect(upload).not.toHaveBeenCalled()
    expect(postMessage).toHaveBeenCalledTimes(1)
  })
})
