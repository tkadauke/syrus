import { StrictMode } from "react"
import { fireEvent, render, screen } from "@testing-library/react"
import { Link, MemoryRouter } from "react-router-dom"
import { expect, it } from "vitest"
import { ActionScope, useActionContext, useActionPublisher } from "./ActionScope"
import type { ActionContext } from "./context"
import { book } from "./testing"

it("retires the previous route scope and republishes mounted context after navigation", () => {
  const seen = new Set<ActionContext>()
  function Publisher() {
    const context = useActionContext()!
    useActionPublisher({ focus: book })
    return (
      <Link
        to="/next"
        onClick={() => {
          expect(context.snapshot()).toMatchObject({ focus: book, account: 1 })
          seen.add(context)
        }}
      >
        {context.snapshot().route}
      </Link>
    )
  }
  render(
    <StrictMode>
      <MemoryRouter>
        <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: {} }}>
          <Publisher />
        </ActionScope>
      </MemoryRouter>
    </StrictMode>
  )
  fireEvent.click(screen.getByRole("link", { name: "/" }))
  expect([...seen][0].snapshot().account).toBe(0)
  fireEvent.click(screen.getByRole("link", { name: "/next" }))
  expect([...seen].map((store) => store.snapshot().route)).toEqual(["/", "/next"])
})

it("retires an optional context even if the page remains mounted when the plugin is disabled", () => {
  let current: string | undefined
  function Page() {
    const context = useActionContext()!
    useActionPublisher({ current: book }, "library")
    return (
      <button
        type="button"
        onClick={() => {
          current = context.snapshot().current?.id
        }}
      >
        Read
      </button>
    )
  }
  const view = (plugins: string[]) => (
    <MemoryRouter>
      <ActionScope bootstrap={{ current_user: { id: 1, role: "user", admin: false, locale: "en" }, app: { enabled_plugins: plugins } }}>
        <Page />
      </ActionScope>
    </MemoryRouter>
  )
  const { rerender } = render(view(["library"]))
  fireEvent.click(screen.getByRole("button"))
  expect(current).toBe(book.id)
  rerender(view([]))
  fireEvent.click(screen.getByRole("button"))
  expect(current).toBeUndefined()
})
