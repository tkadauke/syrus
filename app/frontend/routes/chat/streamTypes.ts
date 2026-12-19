// Chat message-stream render-item types extracted from Chat.tsx.
//
// The stream the chat view renders is a mix of message render items and the
// synthetic timestamp / day-divider markers the builders inject. Lifting
// these types into a leaf module lets the stream-builder helpers move out of the
// 6k-line Chat.tsx without importing types back from it.
import type { ChatRenderItem, ChatScopedEventAuditItem } from "../../api/chats"

export type ChatTimestampItem = { type: "timestamp"; time: string; fullDatetime: string }
export type ChatDayDividerItem = { type: "day_divider"; date: string; label: string }
export type ChatStreamItem = ChatRenderItem | ChatScopedEventAuditItem | ChatTimestampItem | ChatDayDividerItem
