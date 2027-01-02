import { lazy, Suspense, useLayoutEffect, useState } from "react"
import { Button } from "../../components/Button"
import { ColumnsIcon } from "../../components/ColumnsIcon"
import { useT } from "../../hooks/useT"
import { useActionContext } from "../ActionScope"
import type { ActionContext } from "../context"

const Directory = lazy(() => import("./Directory"))
const eventName = "syrus:open-action-inventory"

export function openInventory() {
  return !window.dispatchEvent(new Event(eventName, { cancelable: true }))
}

export function InventoryTrigger({ collapsed, onOpen }: { collapsed: boolean; onOpen: () => void }) {
  const { t } = useT("nav")
  const title = t("inventory.title")
  return (
    <Button
      size={collapsed ? "icon" : "sm"}
      variant="secondary"
      className={collapsed ? "h-9 w-9" : "w-full"}
      aria-label={title}
      aria-haspopup="dialog"
      title={title}
      onClick={() => {
        if (openInventory()) onOpen()
      }}
    >
      <ColumnsIcon className="h-4 w-4" />
      {collapsed ? null : title}
    </Button>
  )
}

export function InventoryHost() {
  const store = useActionContext()
  const [active, setActive] = useState<ActionContext | null>(null)
  useLayoutEffect(() => {
    setActive(null)
    if (!store) return
    function open(event: Event) {
      if (!store?.snapshot().account) return
      event.preventDefault()
      setActive(store)
    }
    window.addEventListener(eventName, open)
    return () => window.removeEventListener(eventName, open)
  }, [store])
  return active && active === store ? (
    <Suspense fallback={null}>
      <Directory store={active} onClose={() => setActive(null)} />
    </Suspense>
  ) : null
}
