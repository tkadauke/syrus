import i18n from "@app/i18n"
import { changeSession } from "../api/terminal"
import { ColumnsIcon } from "@app/components/ColumnsIcon"
import { adapter, type Command, type Invocation, type Provider, type Result } from "@app/actions/types"
import { workspace, type Workspace } from "../terminalActions"

export default {
  source: "server",
  commands(context) {
    if (context.current?.type !== "terminal_workspace") return []
    const t = i18n.getFixedT(null, "terminal")
    const command = (
      key: string,
      inventory: number,
      flow: Exclude<Command["flow"], "protected">,
      target: Command["target"],
      run: (owner: Workspace, invocation: Invocation) => Result | Promise<Result>,
      available: (owner: Workspace) => boolean | string = () => true
    ): Command => ({
      key,
      inventory: [inventory],
      group: t("group"),
      label: t(key),
      aliases: [],
      icon: ColumnsIcon,
      target,
      flow,
      eligible({ focus }) {
        const owner = workspace()
        if (!owner) return false
        if (target === "focus" && (!focus || focus.type !== "terminal" || String(owner.session?.id) !== focus.id || owner.session?.revision !== focus.revision))
          return false
        return available(owner)
      },
      prepare: adapter(
        () => null,
        async (request) => {
          const owner = workspace()
          if (!owner) return { status: "cancelled" }
          return run(owner, request)
        }
      )
    })
    const mutate =
      (key: "terminate" | "remove") =>
      async (owner: Workspace, { context, targets }: Invocation): Promise<Result> => {
        const { id, revision } = targets[0]
        try {
          await changeSession(key, context.account, id, revision)
          return { status: "completed" }
        } finally {
          await owner.refresh()
        }
      }
    const ready = (owner: Workspace) => !!owner.terminal || t("session_unavailable")
    return [
      command("create", 430, "picker", "current", (owner) => {
        owner.openPicker()
        return { status: "handoff" }
      }),
      command("terminate", 431, "confirmation", "focus", mutate("terminate")),
      command("remove", 432, "confirmation", "explicit", mutate("remove")),
      command(
        "split",
        433,
        "direct",
        "focus",
        (owner) => {
          owner.openSplit()
          return { status: "completed" }
        },
        (owner) => !owner.split || t("already_split")
      ),
      command(
        "copy",
        434,
        "direct",
        "focus",
        async (owner) => {
          const selection = owner.terminal?.getSelection()
          if (!selection) return { status: "cancelled" }
          await navigator.clipboard.writeText(selection)
          return { status: "completed" }
        },
        (owner) => (!navigator.clipboard?.writeText ? t("clipboard_unavailable") : !!owner.terminal?.hasSelection() || t("select_text"))
      ),
      command(
        "clear",
        435,
        "confirmation",
        "focus",
        (owner) => {
          owner.terminal!.clear()
          return { status: "completed" }
        },
        ready
      ),
      command(
        "find",
        436,
        "form",
        "focus",
        (owner) => {
          owner.openForm("find")
          return { status: "handoff" }
        },
        ready
      ),
      command("rename", 437, "form", "focus", (owner) => {
        owner.openForm("rename")
        return { status: "handoff" }
      })
    ]
  }
} satisfies Provider
