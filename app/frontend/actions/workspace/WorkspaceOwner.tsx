import { useContext, useState } from "react"
import { useTranslation } from "react-i18next"
import { useNavigate } from "react-router-dom"
import { useActionContext } from "../ActionScope"
import { Button } from "../../components/Button"
import { Modal } from "../../components/Modal"
import { ShortcutsHelpModal } from "../../components/ShortcutsHelpModal"
import { ShortcutPreference } from "../../components/goto/shortcutPreference"
import { useTheme } from "../../contexts/ThemeContext"
import { shell, type Shell } from "./shell"

function Preferences({ close }: { close(): void }) {
  const { t } = useTranslation("nav")
  const preference = useContext(ShortcutPreference)
  return (
    <Modal label={t("workspace_actions.customize")} open onClose={close}>
      <h2 className="mb-3 font-semibold">{t("workspace_actions.customize")}</h2>
      <p className="mb-4 text-sm">{t("workspace_actions.bindings")}</p>
      <Button disabled={preference.saving} onClick={preference.toggle}>
        {t(preference.enabled ? "go_to.shortcut_off" : "go_to.shortcut_on")}
      </Button>
      {preference.failed && <p role="alert">{t("go_to.shortcut_error")}</p>}
      <Button className="mt-3" variant="secondary" onClick={close}>
        {t("go_to.done")}
      </Button>
    </Modal>
  )
}

export function WorkspaceOwner({ prefix, ...controls }: Pick<Shell, "sidebar" | "signOut" | "bug" | "go"> & { prefix: string }) {
  const store = useActionContext()
  const navigate = useNavigate()
  const theme = useTheme()
  const [panel, setPanel] = useState<{ store: typeof store; content: Parameters<Shell["show"]>[0] }>()
  const show: Shell["show"] = (content) => setPanel({ store, content })
  shell.useOwner({
    ...controls,
    show,
    navigate: (path) => navigate(prefix + path),
    scheme: () => theme.setTheme(theme.resolvedTheme === "dark" ? "light" : "dark"),
    shortcuts: () => show((close) => <Preferences close={close} />),
    help: () => show((close) => <ShortcutsHelpModal open onClose={close} />)
  })
  return panel && panel.store === store ? panel.content(() => setPanel(undefined)) : null
}
