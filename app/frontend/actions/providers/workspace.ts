import type { Provider } from "../types"
import { cancelled, command, completed, handoff, label } from "../workspace/owner"
import { shell } from "../workspace/shell"

export default {
  source: "browser",
  commands(context) {
    const ui = shell.get(context)
    if (!ui) return []
    return [
      command(1, "sidebar", "workspace", "grid", "direct", () => {
        ui.sidebar()
        return completed
      }),
      command(2, "scheme", "workspace", "pulse", "direct", async () => ((await ui.scheme()) ? completed : cancelled())),
      command(
        3,
        "fullscreen",
        "workspace",
        "grid",
        "direct",
        async () => {
          if (document.fullscreenElement) await document.exitFullscreen()
          else await document.documentElement.requestFullscreen()
          return completed
        },
        { eligible: () => (document.fullscreenElement || document.fullscreenEnabled ? true : label("fullscreenBlocked")) }
      ),
      command(4, "help", "workspace", "key", "direct", () => {
        ui.help()
        return handoff
      }),
      command(5, "customize", "workspace", "key", "form", () => {
        ui.shortcuts()
        return handoff
      }),
      command(6, "bug", "workspace", "review", "form", () => {
        ui.bug()
        return handoff
      }),
      command(9, "everywhere", "workspace", "search", "picker", () => {
        ui.go()
        return handoff
      }),
      command(11, "theme", "workspace", "grid", "picker", () => {
        ui.navigate("/settings/themes")
        return handoff
      }),
      command(12, "signOut", "workspace", "navigate", "confirmation", async () => ((await ui.signOut()) ? completed : cancelled()))
    ]
  }
} satisfies Provider
