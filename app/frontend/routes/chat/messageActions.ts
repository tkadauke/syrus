import { useQueryClient } from "@tanstack/react-query"
import { useNavigate } from "react-router-dom"
import { useState } from "react"
import { branchChat, createChatBookmark, createChatMessagePin, deleteChatMessagePin, type ChatMessageItem, type ChatPayload } from "../../api/chats"
import { binding, useChatTarget } from "../../actions/chatTargets"
import { openJob } from "../../actions/selectedText"
import { quoteText } from "../../actions/newChatDraft"
import { withRoutePrefix } from "../../lib/routing"
import { mergeChatPayloadUpdate } from "../../lib/chatCache"
import type { ActionFormSpec } from "./ActionForm"
import type { ChatQueryKey } from "./constants"
import { chatPinsPath, chatPinsQueryKey } from "./pins"
import { appendSearch } from "./utils"

export function useMessageActions(item: ChatMessageItem, payload: ChatPayload, queryKey: ChatQueryKey, prefix: string, readOnly: boolean) {
  const navigate = useNavigate()
  const client = useQueryClient()
  const [form, setForm] = useState<ActionFormSpec>()
  const chat = payload.chat.id
  const version = JSON.stringify([chat, item.id, item.entity_revision, item.text, item.pinnable, item.bookmarkable, readOnly])
  const [opened, setOpened] = useState("")
  function show(spec: ActionFormSpec) {
    setOpened(version)
    setForm(spec)
  }
  const path = withRoutePrefix(`/chats/${chat}#message-${item.id}`, prefix)
  const pins = chatPinsPath(chat)
  const refresh = () => client.invalidateQueries({ queryKey: chatPinsQueryKey(chat, queryKey[2]) })
  const target = useChatTarget("focus", "chatMessage", item.text && !item.plugin_message && !readOnly ? String(item.id) : "", version, {
    copyMessage: { run: () => navigator.clipboard.writeText(item.text) },
    copyLink: { run: () => navigator.clipboard.writeText(new URL(path, location.origin).href) },
    pin: item.pinnable
      ? {
          run: async () => {
            await createChatMessagePin(pins, item.id)
            await refresh()
          }
        }
      : undefined,
    unpin: item.pinnable
      ? {
          run: async () => {
            await deleteChatMessagePin(pins, item.id)
            await refresh()
          }
        }
      : undefined,
    bookmark: item.bookmarkable
      ? {
          run: () =>
            show({
              key: "bookmark",
              initial: "",
              detail: item.text,
              submit: async (label) => {
                const updated = await createChatBookmark(appendSearch(payload.paths.app_bookmarks_path, queryKey[2]), item.id, label)
                mergeChatPayloadUpdate(client, queryKey, updated)
              }
            })
        }
      : undefined,
    branch: payload.paths.app_branch_path
      ? {
          run: () =>
            show({
              key: "branch",
              detail: item.text,
              submit: async () => {
                const result = await branchChat(appendSearch(payload.paths.app_branch_path, queryKey[2]), item.id)
                navigate(withRoutePrefix(result.app_path, prefix))
              }
            })
        }
      : undefined,
    messageJob: { run: (request) => openJob(item.text, navigate, request) },
    quote: {
      run: (request) => {
        const composer = binding(request.context, request.context.current, "insertQuote")
        if (!composer?.insert || composer.disabled || request.context.current?.id !== String(chat)) return { status: "cancelled" }
        composer.insert(quoteText(item.text))
      }
    }
  })
  return { target, form: opened === version ? form : undefined, close: () => setForm(undefined) }
}
