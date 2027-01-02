import { owner } from "./owner"
import type { ReactNode } from "react"

export type Shell = {
  sidebar(): void
  scheme(): Promise<boolean>
  help(): void
  bug(): void
  go(): void
  signOut(): Promise<boolean>
  navigate(path: string): void
  shortcuts(): void
  show(content: (close: () => void) => ReactNode): void
}
export const shell = owner<Shell>()
