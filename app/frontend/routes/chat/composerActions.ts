import { useState } from "react"
import { useQueryClient } from "@tanstack/react-query"
import { useActionContext } from "../../actions/ActionScope"
import { clearChatFocus, actionLabel, useChatTarget, type Binding, type Effect } from "../../actions/chatTargets"
import {
  cancelChatShellCommand,
  createScratchpadItem,
  deleteQueuedChatMessage,
  deleteScratchpadItem,
  reorderScratchpadItems,
  updateQueuedChatMessage,
  updateScratchpadItem,
  type ChatPayload,
  type ChatShellCommandRecord
} from "../../api/chats"
import { mergeChatPayloadUpdate } from "../../lib/chatCache"
import type { ActionFormSpec } from "./ActionForm"
import type { ChatQueryKey } from "./constants"
import { appendSearch } from "./utils"

type ComposerControls = {
  focus(): void
  attach(): void
  dictate?: Binding
  queue?: Binding
  schedule(): void
  scheduleDisabled?: string
  insert(text: string): void
  busy: boolean
  files?: number[]
  draft: string
  shell: ChatShellCommandRecord | null
  updateShell(record: ChatShellCommandRecord): void
}

export function useComposerActions(payload: ChatPayload, queryKey: ChatQueryKey, controls: ComposerControls) {
  const store = useActionContext()
  const client = useQueryClient()
  const chatId = payload.chat.id
  const queued = payload.queued_messages ?? []
  const notes = payload.scratchpad_items ?? []
  const questions = payload.agent_questions ?? []
  const { shell, busy, draft } = controls
  const version = JSON.stringify([
    chatId,
    draft,
    controls.files,
    controls.queue?.disabled,
    controls.scheduleDisabled,
    busy,
    queued,
    notes,
    questions,
    shell?.id,
    shell?.running,
    shell?.cancellable,
    controls.dictate?.disabled
  ])
  const [opened, setOpened] = useState<{ version: string; spec: ActionFormSpec }>()
  function show(spec: ActionFormSpec) {
    setOpened({ version, spec })
  }
  async function merge(result: Promise<ChatPayload>) {
    mergeChatPayloadUpdate(client, queryKey, await result)
  }
  function choice<T extends { id: number; action_revision?: string }>(type: string, items: T[], run: (item: T) => ReturnType<Effect>): Binding | undefined {
    if (!items.length) return
    return {
      run: ({ targets: [target] }) => {
        const item = items.find((row) => String(row.id) === target.id)
        if (!item || target.type !== type || (type !== "questions" && target.revision !== item.action_revision)) return { status: "cancelled" }
        return run(item)
      }
    }
  }
  const disabled = busy ? actionLabel("busy") : undefined
  function path(url: string, item: { action_revision?: string }) {
    const search = new URLSearchParams(queryKey[2])
    search.set("action_revision", item.action_revision!)
    return appendSearch(url, "?" + search)
  }
  useChatTarget("current", "chat", payload.chat.read_only ? "" : String(chatId), version, {
    focus: { run: controls.focus, disabled },
    attach: { run: controls.attach, disabled },
    dictate: controls.dictate && { ...controls.dictate, disabled: disabled || controls.dictate.disabled },
    insertQuote: { run: controls.focus, insert: controls.insert, disabled },
    queue: controls.queue && {
      disabled: disabled || controls.queue.disabled,
      run: (request) =>
        show({
          key: "queue",
          detail: actionLabel("queueHint") + "\n" + draft,
          submit: async () => {
            await controls.queue?.run(request)
          }
        })
    },
    schedule: { run: controls.schedule, disabled: disabled || controls.scheduleDisabled },
    editQueued: choice("queued", queued, (item) =>
      show({ key: "editQueued", initial: item.text, submit: (value) => merge(updateQueuedChatMessage(path(item.app_update_path, item), value)) })
    ),
    removeQueued: choice("queued", queued, (item) => merge(deleteQueuedChatMessage(path(item.app_delete_path, item)))),
    addNote: { run: () => show({ key: "addNote", initial: "", submit: (value) => merge(createScratchpadItem(chatId, value)) }) },
    editNote: choice("notes", notes, (item) =>
      show({ key: "editNote", initial: item.text ?? item.content, submit: (value) => merge(updateScratchpadItem(path(item.app_update_path, item), value)) })
    ),
    deleteNote: choice("notes", notes, (item) => merge(deleteScratchpadItem(path(item.app_delete_path, item)))),
    reorder:
      notes.length > 1
        ? choice("notes", notes, (item) =>
            show({
              key: "reorder",
              detail: item.content,
              positions: notes.length,
              initial: String(notes.indexOf(item)),
              submit: (value) => {
                const ids = notes.filter((note) => note.id !== item.id).map((note) => note.id)
                ids.splice(Number(value), 0, item.id)
                return merge(
                  reorderScratchpadItems(
                    chatId,
                    ids,
                    notes.map((note) => note.id)
                  )
                )
              }
            })
          )
        : undefined,
    answer: choice("questions", questions, (item) => {
      const card = document.getElementById("agent-question-" + item.id)
      const field = card?.querySelector<HTMLElement>("textarea,input,button")
      if (!field) return { status: "cancelled" }
      field.focus()
      card?.scrollIntoView?.({ block: "center" })
    }),
    stopShell: shell?.running
      ? {
          disabled: shell.cancellable ? undefined : actionLabel("starting"),
          run: async ({ targets: [target] }) => {
            if (target.type !== "shell" || target.id !== String(shell.id)) return { status: "cancelled" }
            controls.updateShell(await cancelChatShellCommand(String(chatId), shell.id))
          }
        }
      : undefined
  })
  return {
    form: opened?.version === version ? opened.spec : undefined,
    close: () => setOpened(undefined),
    clearFocus: () => {
      if (store) clearChatFocus(store)
    }
  }
}
