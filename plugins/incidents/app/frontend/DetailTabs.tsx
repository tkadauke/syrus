import { useId, type ReactNode } from "react"
import { underlineTabClass } from "@app/components/Tabs"
import { useT } from "@app/hooks/useT"

export function DetailTabs({
  names,
  active,
  select,
  children,
  label
}: {
  names: string[]
  active: string
  select: (key: string) => void
  children: ReactNode
  label: string
}) {
  const id = useId()
  const { t } = useT("incidents")
  return (
    <>
      <div role="tablist" aria-label={label} className="flex shrink-0 gap-5 overflow-x-auto border-b border-border text-sm">
        {names.map((name, index) => (
          <button
            type="button"
            role="tab"
            id={id + name}
            key={name}
            aria-controls={id}
            aria-selected={active === name}
            tabIndex={active === name ? 0 : -1}
            className={underlineTabClass(
              active === name,
              "inline-flex items-center gap-2 py-3",
              undefined,
              "border-transparent text-text-secondary hover:text-text-primary"
            )}
            onClick={() => select(name)}
            onKeyDown={(event) => {
              const keys: Record<string, number> = { ArrowLeft: index - 1, ArrowRight: index + 1, Home: 0, End: names.length - 1 }
              const next = keys[event.key]
              if (typeof next !== "number") return
              event.preventDefault()
              const target = names[(next + names.length) % names.length]
              document.getElementById(id + target)?.focus()
              select(target)
            }}
          >
            {name === "comments" && (
              <svg aria-hidden="true" className="size-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7">
                <path d="M3 21V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H8z" />
              </svg>
            )}
            {name === "timeline" && (
              <svg aria-hidden="true" className="size-4" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7">
                <path d="M3 4v6h6M3 10a9 9 0 1 1 2 8M12 6v6l4 2" />
              </svg>
            )}
            {t(name)}
          </button>
        ))}
      </div>
      <div role="tabpanel" tabIndex={0} id={id} aria-labelledby={id + active} className="min-h-0 flex-1 flex flex-col">
        {children}
      </div>
    </>
  )
}
