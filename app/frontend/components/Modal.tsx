import { useEffect, useRef } from "react"
import type { MouseEvent as ReactMouseEvent, ReactNode, RefObject } from "react"
import { createPortal } from "react-dom"
import { registerDismissLayer } from "../lib/dismissLayers"

export interface ModalProps {
  open: boolean
  onClose: () => void
  children: ReactNode
  className?: string
  backdropClassName?: string
  label?: string
  labelledBy?: string
  closeOnBackdropClick?: boolean
  closeOnEscape?: boolean
  ignoreForScreenshotCapture?: boolean
  initialFocusRef?: RefObject<HTMLElement | null>
  // Where focus returns when the element focused at open has left the page,
  // e.g. a trigger the layout re-rendered while the modal was open.
  returnFocusTo?: () => HTMLElement | null
}

const FOCUSABLE_SELECTOR =
  'a[href], button:not([disabled]), textarea:not([disabled]), input:not([disabled]), select:not([disabled]), [tabindex]:not([tabindex="-1"])'

const DEFAULT_BACKDROP_CLASSES = "fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4"
const DEFAULT_PANEL_CLASSES = "w-full max-w-sm rounded-[var(--radius-panel)] bg-surface p-5 shadow-[var(--shadow-panel)]"

// Shared modal/dialog primitive: portal, backdrop, escape-key close,
// backdrop-click close, and a basic focus trap in one place instead of
// each caller (ConfirmDialog, AddRepositoryModal, ConfigureAgentModal,
// GithubTokenModal, GeminiSetupSheet, ImageAnnotationModal,
// FilePreviewModal, DocumentPreviewModal, …) reimplementing its own
// copy-pasted keydown listener and backdrop div.
export function Modal({
  open,
  onClose,
  children,
  className,
  backdropClassName,
  label,
  labelledBy,
  closeOnBackdropClick = true,
  closeOnEscape = true,
  ignoreForScreenshotCapture = false,
  initialFocusRef,
  returnFocusTo
}: ModalProps) {
  const panelRef = useRef<HTMLDivElement>(null)
  const previouslyFocusedRef = useRef<HTMLElement | null>(null)

  // Callers frequently pass inline callbacks (e.g. `onClose={() => setOpen(false)}`)
  // and inline refs, so these props get a new identity on every parent render --
  // including renders triggered by typing into a field inside the modal. Reading
  // them through refs keeps the effect below scoped to `open` transitions only;
  // otherwise every keystroke re-ran the initial-focus logic and yanked focus
  // back to the panel's first focusable element after each character.
  const onCloseRef = useRef(onClose)
  onCloseRef.current = onClose
  const closeOnEscapeRef = useRef(closeOnEscape)
  closeOnEscapeRef.current = closeOnEscape
  const initialFocusRef_ = useRef(initialFocusRef)
  initialFocusRef_.current = initialFocusRef
  const returnFocusToRef = useRef(returnFocusTo)
  returnFocusToRef.current = returnFocusTo

  useEffect(() => {
    if (!open) return

    previouslyFocusedRef.current = document.activeElement as HTMLElement | null

    const target = initialFocusRef_.current?.current ?? panelRef.current?.querySelector<HTMLElement>(FOCUSABLE_SELECTOR) ?? panelRef.current
    target?.focus()

    function onKeyDown(event: KeyboardEvent) {
      if (event.key === "Escape") {
        if (closeOnEscapeRef.current) onCloseRef.current()
        return
      }

      if (event.key !== "Tab") return

      const panel = panelRef.current
      if (!panel) return

      const focusable = Array.from(panel.querySelectorAll<HTMLElement>(FOCUSABLE_SELECTOR))
      if (focusable.length === 0) {
        event.preventDefault()
        return
      }

      const first = focusable[0]
      const last = focusable[focusable.length - 1]

      if (event.shiftKey && document.activeElement === first) {
        event.preventDefault()
        last.focus()
      } else if (!event.shiftKey && document.activeElement === last) {
        event.preventDefault()
        first.focus()
      }
    }

    document.addEventListener("keydown", onKeyDown)
    const unregister = registerDismissLayer(() => onCloseRef.current())
    return () => {
      unregister()
      document.removeEventListener("keydown", onKeyDown)
      const previous = previouslyFocusedRef.current
      const target = previous?.isConnected ? previous : (returnFocusToRef.current?.() ?? previous)
      target?.focus?.()
    }
  }, [open])

  if (!open) return null

  function onBackdropClick(event: ReactMouseEvent<HTMLDivElement>) {
    if (event.target !== event.currentTarget) return
    if (closeOnBackdropClick) onClose()
  }

  return createPortal(
    <div
      className={backdropClassName || DEFAULT_BACKDROP_CLASSES}
      data-html2canvas-ignore={ignoreForScreenshotCapture || undefined}
      onClick={onBackdropClick}
      role="presentation"
    >
      <div
        aria-label={labelledBy ? undefined : label}
        aria-labelledby={labelledBy}
        aria-modal="true"
        className={className || DEFAULT_PANEL_CLASSES}
        ref={panelRef}
        role="dialog"
        tabIndex={-1}
      >
        {children}
      </div>
    </div>,
    document.body
  )
}
