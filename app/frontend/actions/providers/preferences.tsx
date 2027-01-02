import { GoToIcon } from "../../components/goto/icons"
import i18n from "../../i18n"
import { currentShortcut, parseShortcut, saveShortcut, type Shortcut } from "../preferences"
import { clearRecentActions } from "../recent"
import { adapter, type Provider } from "../types"

function KeyIcon({ className }: { className?: string }) {
  return <GoToIcon name="key" className={className} />
}

export default {
  source: "browser",
  commands({ account }) {
    const expected = currentShortcut(account)
    if (!expected) return []
    const t = i18n.getFixedT(null, "settings", "action_preferences")
    const common = {
      group: t("group"),
      aliases: [],
      icon: KeyIcon,
      target: "global" as const,
      eligible: () => currentShortcut(account) === expected
    }
    const update = async (shortcut: Shortcut) => {
      try {
        await saveShortcut(account, expected, shortcut)
      } catch (cause) {
        throw new Error(t("failed"), { cause })
      }
      return { status: "completed" as const, message: shortcut.enabled ? t("saved", shortcut) : t("disabled") }
    }
    return [
      {
        ...common,
        key: "manage",
        inventory: [698],
        label: t("manage"),
        flow: "picker",
        prepare: adapter(parseShortcut, (_, choice) => update(choice))
      },
      {
        ...common,
        key: "toggle",
        inventory: [699],
        label: t("toggle"),
        flow: "direct",
        prepare: () => () => update({ ...expected, enabled: !expected.enabled })
      },
      {
        ...common,
        key: "clear",
        inventory: [700],
        label: t("clear"),
        flow: "confirmation",
        prepare: () => async () => {
          try {
            clearRecentActions(account)
          } catch (cause) {
            throw new Error(t("failed"), { cause })
          }
          return { status: "completed", message: t("cleared") }
        }
      }
    ]
  }
} satisfies Provider
