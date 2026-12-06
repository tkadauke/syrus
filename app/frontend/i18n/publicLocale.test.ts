import { beforeEach, describe, expect, it, vi } from "vitest"
import {
  detectBrowserLocale,
  dismissTeaching,
  markPublicLocaleReconciled,
  PUBLIC_LOCALE_STORAGE_KEY,
  readPublicLocale,
  supportedLocale,
  teachingDismissed,
  writePublicLocale
} from "./publicLocale"

describe("public locale preference", () => {
  beforeEach(() => localStorage.clear())

  it("matches ordered browser languages by full or base tag", () => {
    expect(detectBrowserLocale(["fr-FR", "de-DE", "la"])).toBe("de")
    expect(detectBrowserLocale(["LA", "de"])).toBe("la")
    expect(detectBrowserLocale(["fr", "es"])).toBe("en")
    expect(detectBrowserLocale([])).toBe("en")
  })

  it("rejects malformed and unsupported locale values", () => {
    expect(supportedLocale("de_DE")).toBe("de")
    expect(supportedLocale("klingon")).toBeNull()
    expect(supportedLocale({ locale: "de" })).toBeNull()
    localStorage.setItem(PUBLIC_LOCALE_STORAGE_KEY, "not-json")
    expect(readPublicLocale()).toBeNull()
  })

  it("persists pending selection and reconciliation separately from teaching", () => {
    writePublicLocale({ locale: "la", pending: true })
    expect(readPublicLocale()).toEqual({ locale: "la", pending: true })
    markPublicLocaleReconciled("la")
    expect(readPublicLocale()).toEqual({ locale: "la", pending: false })
    expect(teachingDismissed()).toBe(false)
    dismissTeaching()
    expect(teachingDismissed()).toBe(true)
  })

  it("continues safely when storage is inaccessible", () => {
    const get = vi.spyOn(Storage.prototype, "getItem").mockImplementation(() => {
      throw new DOMException("denied")
    })
    const set = vi.spyOn(Storage.prototype, "setItem").mockImplementation(() => {
      throw new DOMException("denied")
    })
    expect(readPublicLocale()).toBeNull()
    expect(() => writePublicLocale({ locale: "de", pending: true })).not.toThrow()
    expect(teachingDismissed()).toBe(false)
    expect(() => dismissTeaching()).not.toThrow()
    get.mockRestore()
    set.mockRestore()
  })
})
