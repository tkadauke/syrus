import { ownerCommand as command } from "../chatTargets"
import type { Provider } from "../types"

export default {
  source: "browser",
  commands: () => [
    command(63, "message", "copyMessage", "focus", "direct"),
    command(64, "message", "copyLink", "focus", "direct"),
    command(70, "message", "quote", "focus", "direct"),
    command(72, "composer", "focus", "current", "direct"),
    command(73, "composer", "attach", "current", "picker"),
    command(74, "composer", "dictate", "current", "picker"),
    command(715, "attachment", "download", "focus", "direct"),
    command(716, "attachment", "filename", "focus", "direct"),
    command(717, "attachment", "image", "focus", "direct"),
    command(718, "attachment", "preview", "focus", "direct"),
    command(719, "attachment", "reuse", "focus", "form")
  ]
} satisfies Provider
