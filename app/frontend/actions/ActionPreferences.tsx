import { useState } from "react"
import { useMutation } from "@tanstack/react-query"
import { Button } from "../components/Button"
import { Checkbox } from "../components/Checkbox"
import { Input } from "../components/Input"
import { SectionHeading } from "../components/Heading"
import { GoToIcon } from "../components/goto/icons"
import { useConfirm } from "../hooks/useConfirm"
import { useT } from "../hooks/useT"
import { currentShortcut, defaultShortcut, saveShortcut, shortcutError, useActionPreferences, type Shortcut } from "./preferences"
import { clearRecentActions } from "./recent"

export function ActionPreferences() {
  const { account, shortcut, reserved } = useActionPreferences()
  if (!account || !shortcut) return null
  return <PreferencesPanel key={account} account={account} shortcut={shortcut} reserved={reserved} />
}

function PreferencesPanel({ account, shortcut, reserved }: { account: number; shortcut: Shortcut; reserved: readonly string[] }) {
  const { t } = useT("settings", { keyPrefix: "action_preferences" })
  const { confirm, dialog } = useConfirm()
  const save = useMutation({ mutationFn: (choice: Shortcut) => saveShortcut(account, shortcut, choice) })
  const clear = useMutation({
    mutationFn: async () => {
      if (!currentShortcut(account)) throw new Error("Stale account")
      clearRecentActions(account)
    }
  })
  return (
    <section className="space-y-3 rounded-xl border border-border bg-surface p-4 text-sm text-text-primary">
      <SectionHeading>{t("manage")}</SectionHeading>
      <p className="text-text-secondary">{t("hint")}</p>
      <ShortcutPicker key={JSON.stringify(shortcut)} shortcut={shortcut} onChoose={save.mutate} busy={save.isPending} />
      <Checkbox
        label={t("toggle")}
        checked={shortcut.enabled}
        disabled={save.isPending || (!shortcut.enabled && !!shortcutError(shortcut.character, reserved))}
        onChange={() => save.mutate({ ...shortcut, enabled: !shortcut.enabled })}
      />
      {save.isError && (
        <p role="alert" className="text-danger">
          {t("failed")}
        </p>
      )}
      <div className="border-t border-border pt-3">
        <Button
          variant="secondary"
          onClick={async () => {
            if (await confirm({ message: t("confirm"), confirmLabel: t("clear"), destructive: true })) clear.mutate()
          }}
        >
          {t("clear")}
        </Button>
        {clear.isSuccess && <p role="status">{t("cleared")}</p>}
        {clear.isError && (
          <p role="alert" className="text-danger">
            {t("failed")}
          </p>
        )}
      </div>
      {dialog}
    </section>
  )
}

// The palette can pass the selected value directly to prepare(row, value).
export function ShortcutPicker({ shortcut, onChoose, busy }: { shortcut: Shortcut; onChoose: (choice: Shortcut) => void; busy: boolean }) {
  const { t } = useT("settings", { keyPrefix: "action_preferences" })
  const [character, setCharacter] = useState(shortcut.character)
  const { reserved } = useActionPreferences()
  const error = shortcutError(character, reserved)
  const existingConflict = error === "conflict" && shortcut.enabled && character === shortcut.character
  return (
    <fieldset disabled={busy} className="space-y-1">
      <legend className="mb-1 text-xs font-semibold uppercase tracking-wider text-text-secondary">{t("options")}</legend>
      {[">", "!", null].map((key) => {
        const selected = key ? shortcut.enabled && shortcut.character === key : !shortcut.enabled
        return (
          <button
            type="button"
            key={key ?? "off"}
            aria-pressed={selected}
            className={`flex w-full items-center gap-3 rounded-lg px-3 py-2 font-semibold ${selected ? "bg-brand/10 text-brand" : "hover:bg-surface-raised"}`}
            onClick={() => onChoose({ character: key ?? shortcut.character, enabled: key !== null })}
          >
            <span className="rounded-lg bg-surface-raised p-2">
              <GoToIcon name="key" />
            </span>
            {key ?? t("disabled")}
          </button>
        )
      })}
      <form
        className="flex flex-wrap items-end gap-2 pt-2"
        onSubmit={(event) => {
          event.preventDefault()
          if (!error) onChoose({ character, enabled: true })
        }}
      >
        <label className="min-w-0 space-y-1">
          {t("character")}
          <Input
            required
            value={character}
            invalid={!!error}
            onFocus={(event) => event.target.select()}
            onChange={(event) => setCharacter(event.target.value)}
          />
        </label>
        <Button type="submit" disabled={!!error}>
          {t("save")}
        </Button>
        <Button
          type="button"
          variant="secondary"
          onClick={() => {
            setCharacter(defaultShortcut.character)
            onChoose(defaultShortcut)
          }}
        >
          {t("reset")}
        </Button>
      </form>
      {error && (
        <p role="alert" className="text-danger">
          {t(existingConflict ? "existing_conflict" : error)}
        </p>
      )}
    </fieldset>
  )
}
