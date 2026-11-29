import { beforeEach, describe, expect, it, vi } from "vitest"
import { uploadChatAttachment } from "../../api/chats"
import { __resetNativeIntakeForTests, importNativeIntake } from "./nativeIntake"

vi.mock("../../api/chats", () => ({ uploadChatAttachment: vi.fn() }))

const upload = vi.mocked(uploadChatAttachment)

describe("native chat intake", () => {
  beforeEach(() => {
    __resetNativeIntakeForTests()
    delete window.webkit
    window.history.replaceState({}, "", "/chats/7")
    upload.mockReset()
  })

  it("is an ordinary-browser no-op", async () => {
    const onText = vi.fn()
    await importNativeIntake("7", onText, vi.fn(), vi.fn())
    expect(onText).not.toHaveBeenCalled()
  })

  it("imports text and acknowledges it once", async () => {
    const postMessage = vi
      .fn()
      .mockResolvedValueOnce([{ id: "one", kind: "text", value: "shared text", size: 11 }])
      .mockResolvedValueOnce(true)
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    const onText = vi.fn()
    await importNativeIntake("7", onText, vi.fn(), vi.fn())
    expect(onText).toHaveBeenCalledWith("shared text")
    expect(postMessage).toHaveBeenLastCalledWith({ action: "acknowledge", id: "one" })
  })

  it("keeps an interrupted file staged for a later retry", async () => {
    const item = { id: "file-one", kind: "file", name: "notes.txt", mimeType: "text/plain", size: 5 }
    const postMessage = vi.fn().mockResolvedValueOnce([item]).mockResolvedValueOnce(btoa("hello"))
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    upload.mockRejectedValueOnce(new Error("offline"))
    const onError = vi.fn()
    await importNativeIntake("7", vi.fn(), vi.fn(), onError)
    expect(onError).toHaveBeenCalled()
    expect(postMessage).not.toHaveBeenCalledWith({ action: "acknowledge", id: "file-one" })
  })

  it("ignores intake addressed to a different chat", async () => {
    const postMessage = vi.fn().mockResolvedValue([{ id: "other", kind: "text", value: "no", size: 2, chatPath: "/chats/8" }])
    window.webkit = { messageHandlers: { syrusIntake: { postMessage } } }
    const onText = vi.fn()
    await importNativeIntake("7", onText, vi.fn(), vi.fn())
    expect(onText).not.toHaveBeenCalled()
    expect(postMessage).toHaveBeenCalledTimes(1)
  })
})
