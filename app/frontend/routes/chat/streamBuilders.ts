// Message-stream builder helpers extracted from Chat.tsx.
//
// Turn the raw message list into the ordered render stream: inject
// timestamp/day-divider markers, transform a
// single message into its render item (delegating tool/system messages to the
// systemMessages parsers), and the small grouping/anchor predicates. Pure over
// the shared utils, systemMessages, and chat types; imported back by the
// MessageStream components.
import type { ChatMessageItem, ChatRenderItem, ChatScopedEventAuditItem, ChatToolGroupCall, ChatToolGroupItem } from "../../api/chats"
import type { ChatStreamItem } from "./streamTypes"
import { contentInput, contentRecord, dayDividerLabel, sameLocalDay } from "./utils"
import { structuredTool, systemMessage } from "./systemMessages"
import {
  NO_ARGUMENTS_SENTINEL,
  fullResultBody,
  fullResultBodyUnbounded,
  isPlainObject,
  normalizedToolCardParsedResult,
  parsedToolResult,
  shortenWorkspacePaths,
  simpleToolProgressLabel,
  toolPresentation,
  toolResultPresentation
} from "./toolRendering"
import { isReadOnlyToolName } from "../../toolPresentationRegistry"
import { measureSync } from "../../lib/performanceMarkers"
import { intlLocale, validTimeZone } from "../../lib/relativeTime"

// Groups are tracked per "parent" tool_use id rather than a single global
// "last open group": a nested Agent/Task call's own tool_use/tool_result
// pair interleaves with the still-open outer call, so pairing by adjacency
// alone (the previous behavior) orphaned the outer group. ROOT_KEY is
// the bucket for calls with no parent (message.parent_tool_use_id unset).
const ROOT_KEY = "\0root"
const TOOL_CARD_CONTEXT_CALL_LIMIT = 50
const CONTEXTUAL_TOOL_RESULT_NAMES = new Set(["list_repo_documents", "list_tags"])

type OpenCall = {
  call: ChatToolGroupCall
  group: ChatToolGroupItem
  container: ChatRenderItem[]
}

type CachedToolResult = {
  content: unknown
  rawResult: unknown
  unboundedBody: string
  body: string
  parsed: unknown
}

export type ChatRenderCache = {
  results: Map<number, CachedToolResult>
  previousItems: ChatRenderItem[]
  previousRevisions: Map<string, string>
  messageSequence: Array<{ id: number; revision: string }>
  checkpoints: RenderCheckpoint[]
  retiredToolUseIds: string
  lastDerivation: { reusedMessageCount: number; rebuiltMessageCount: number; fullRebuild: boolean }
}

export function createChatRenderCache(): ChatRenderCache {
  return {
    results: new Map(),
    previousItems: [],
    previousRevisions: new Map(),
    messageSequence: [],
    checkpoints: [],
    retiredToolUseIds: "",
    lastDerivation: { reusedMessageCount: 0, rebuiltMessageCount: 0, fullRebuild: true }
  }
}

type RenderCheckpoint = {
  messageCount: number
  itemCount: number
  settledContextCalls: NonNullable<ChatToolGroupCall["context_calls"]>
  priorResults: Map<string, unknown>
}

const legacyMessageIdentities = new WeakMap<ChatMessageItem, number>()
let nextLegacyMessageIdentity = 1

export function renderChatMessages(messages: ChatMessageItem[], cache?: ChatRenderCache): ChatRenderItem[] {
  const metadata = transcriptMetadata(messages)
  return measureSync(
    "chat.transcript.derive",
    () => {
      const result = renderChatMessagesUnmeasured(messages, cache)
      if (cache) {
        metadata.reused_prefix_message_count = cache.lastDerivation.reusedMessageCount
        metadata.rebuilt_message_count = cache.lastDerivation.rebuiltMessageCount
        metadata.full_rebuild = cache.lastDerivation.fullRebuild
      }
      return result
    },
    {
      metadata,
      thresholdMs: 8,
      sampleRate: 0.2,
      maxPerSession: 20
    }
  )
}

function renderChatMessagesUnmeasured(messages: ChatMessageItem[], cache?: ChatRenderCache): ChatRenderItem[] {
  const retiredToolUseIds = new Set(
    messages
      .filter((message) => message.pending_action_retired && message.pending_action_retirement_hides_message)
      .map(toolUseIdFor)
      .filter((id): id is string => Boolean(id))
  )
  const retiredFingerprint = [...retiredToolUseIds].sort().join("\0")
  const sequence = messages.map((message) => ({ id: message.id, revision: sourceMessageRevision(message) }))
  const changedIndex = cache ? earliestChangedMessage(cache.messageSequence, sequence) : 0
  const structuralChange = cache ? structurallyChanged(cache.messageSequence, sequence) : true
  const checkpoint =
    cache && !structuralChange && cache.retiredToolUseIds === retiredFingerprint ? latestCheckpoint(cache.checkpoints, changedIndex) : undefined
  const startIndex = checkpoint?.messageCount ?? 0
  const items: ChatRenderItem[] = checkpoint ? cache!.previousItems.slice(0, checkpoint.itemCount) : []
  const containerByParentKey = new Map<string, ChatRenderItem[]>([[ROOT_KEY, items]])
  const lastGroupByParentKey = new Map<string, ChatToolGroupItem | null>([[ROOT_KEY, null]])
  const openCallsByToolUseId = new Map<string, OpenCall>()
  const settledContextCalls: NonNullable<ChatToolGroupCall["context_calls"]> = checkpoint ? [...checkpoint.settledContextCalls] : []
  const priorResults = checkpoint ? new Map(checkpoint.priorResults) : new Map<string, unknown>()
  const messageRevisions = new Map<number, string>()
  const callRevisionParts = new Map<number, string[]>()
  const checkpoints: RenderCheckpoint[] = checkpoint ? cache!.checkpoints.filter((candidate) => candidate.messageCount <= checkpoint.messageCount) : []

  for (let messageIndex = startIndex; messageIndex < messages.length; messageIndex += 1) {
    const message = messages[messageIndex]
    const messageRevision = sequence[messageIndex].revision
    messageRevisions.set(message.id, messageRevision)
    if (messageIndex > startIndex && messages[messageIndex - 1]?.scoped_event_turn?.id !== message.scoped_event_turn?.id) {
      lastGroupByParentKey.set(ROOT_KEY, null)
    }
    if (
      (message.pending_action_retired && message.pending_action_retirement_hides_message) ||
      (message.role === "tool_result" && retiredToolUseIds.has(toolResultRefIdFor(message) || ""))
    )
      continue
    if (groupableToolUse(message)) {
      const toolName = message.tool_name || ""
      const presentation = toolPresentation(toolName, contentInput(message.content))
      const tool = presentation.display_label
      const parentKey = message.parent_tool_use_id && containerByParentKey.has(message.parent_tool_use_id) ? message.parent_tool_use_id : ROOT_KEY
      const container = containerByParentKey.get(parentKey) as ChatRenderItem[]
      const call: ChatToolGroupCall = {
        message_id: message.id,
        content_path: contentRecord(message.content)?.truncated === true ? String(contentRecord(message.content)?.content_path || "") : undefined,
        tool_name: presentation.name,
        raw_name: presentation.raw_name,
        detail: presentation.argument_summary,
        display_label: presentation.display_label,
        progress_label: simpleToolProgressLabel(toolName),
        raw_payload: presentation.raw_payload,
        result_body: "",
        result_settled: false,
        result_error: false,
        result_kind: "unknown",
        result_summary: "",
        context_calls: settledContextCalls.slice(-TOOL_CARD_CONTEXT_CALL_LIMIT),
        prior_results: Object.fromEntries(priorResults),
        // ChatPendingAction::anchor_to_tool_call! always anchors onto the
        // tool_use message, never the paired tool_result -- so this is the
        // only message carrying a live pending_action for the whole call.
        // Seeded here (rather than left to the tool_result settle branch
        // below) so it's available even before the result arrives, and so a
        // tool_result message that never carries pending_action doesn't
        // clobber it back to null.
        pending_action: message.pending_action ?? null,
        nested: [],
        scoped_event_turn: message.scoped_event_turn ?? null
      }
      callRevisionParts.set(message.id, [messageRevision])

      const lastGroup = lastGroupByParentKey.get(parentKey) ?? null
      let group: ChatToolGroupItem
      if (lastGroup !== null && canJoinToolGroup(lastGroup, presentation.name, tool)) {
        lastGroup.calls.push(call)
        group = lastGroup
      } else {
        group = { type: "tool_group", tool, calls: [call], scoped_event_turn: message.scoped_event_turn ?? null }
        container.push(group)
        lastGroupByParentKey.set(parentKey, group)
      }
      updateToolGroupState(group)

      const toolUseId = toolUseIdFor(message)
      if (toolUseId) {
        openCallsByToolUseId.set(toolUseId, { call, group, container })
        containerByParentKey.set(toolUseId, call.nested!)
        lastGroupByParentKey.set(toolUseId, null)
      }
    } else if (groupableToolResult(message)) {
      const refId = toolResultRefIdFor(message)
      let open = refId ? openCallsByToolUseId.get(refId) : undefined
      if (!open && !refId) {
        // No tool_use_id on the result content to key off of (older data
        // predating id-based tagging) -- fall back to the pre-nesting
        // behavior of pairing with the most recently opened call at the
        // same level.
        const parentKey = message.parent_tool_use_id && containerByParentKey.has(message.parent_tool_use_id) ? message.parent_tool_use_id : ROOT_KEY
        const lastGroup = lastGroupByParentKey.get(parentKey) ?? null
        const lastCall = lastGroup?.calls.at(-1)
        if (lastGroup && lastCall) open = { call: lastCall, group: lastGroup, container: containerByParentKey.get(parentKey)! }
      }

      if (open && open.call.result_settled !== true) {
        callRevisionParts.get(open.call.message_id)?.push(messageRevision)
        const content = contentRecord(message.content)
        const rawResult = content ? (content.content ?? content.result) : (message.content ?? message.text)
        const cached = cache?.results.get(message.id)
        const derived = cached && cached.rawResult === rawResult ? cached : deriveToolResult(message.content, rawResult, Boolean(content))
        cache?.results.set(message.id, derived)
        const { unboundedBody, body, parsed: parsedResult } = derived
        open.call.result_body = body
        if (content?.truncated === true) open.call.content_path = String(content.content_path || "")
        open.call.result_json = parsedResult
        open.call.result_settled = true
        open.call.result_error = content?.is_error === true
        open.call.result_benign_cleanup = content?.benign_cleanup === true
        // The tool_result message itself essentially never carries its own
        // pending_action (anchoring happens on the tool_use message above),
        // but prefer it if some future call shape does -- otherwise keep
        // whatever the tool_use message already seeded.
        open.call.pending_action = message.pending_action ?? open.call.pending_action ?? null
        const resultPresentation = toolResultPresentation(
          open.call.tool_name,
          open.call.result_body,
          open.call.result_error,
          unboundedBody,
          isPlainObject(open.call.raw_payload) ? open.call.raw_payload : {},
          parsedResult,
          open.call.context_calls,
          open.call.prior_results
        )
        open.call.result_kind = resultPresentation.kind
        open.call.result_summary = resultPresentation.summary
        open.call.summary_metadata = resultPresentation.metadata
        settledContextCalls.push({ tool_name: open.call.raw_name || open.call.tool_name, input: open.call.raw_payload, result: parsedResult })
        if (settledContextCalls.length > TOOL_CARD_CONTEXT_CALL_LIMIT) settledContextCalls.shift()
        if (CONTEXTUAL_TOOL_RESULT_NAMES.has(open.call.tool_name)) {
          priorResults.set(open.call.tool_name, normalizedToolCardParsedResult(parsedResult))
        }
        updateToolGroupState(open.group)
        if (refId) openCallsByToolUseId.delete(refId)
      } else {
        resetLastGroup(message, lastGroupByParentKey)
        const item = renderMessage(message)
        if (item) items.push(item)
      }
    } else {
      resetLastGroup(message, lastGroupByParentKey)
      const item = renderMessage(message)
      if (item?.type === "message" && item.role === "assistant") collapseSettledToolGroups(items)
      if (item) items.push(item)
      if (openCallsByToolUseId.size === 0) {
        checkpoints.push({
          messageCount: messageIndex + 1,
          itemCount: items.length,
          settledContextCalls: [...settledContextCalls],
          priorResults: new Map(priorResults)
        })
      }
    }
  }

  const { items: pruned, retainedPrefixCounts } = pruneBenignDanglingToolGroupsWithPrefixCounts(items)
  if (!cache) return pruned
  for (const candidate of checkpoints) {
    candidate.itemCount = retainedPrefixCounts[candidate.itemCount] ?? pruned.length
  }
  const nextRevisions = new Map(
    pruned.map((item, index) => {
      const identity = renderIdentity(item)
      const retainedRevision = checkpoint && index < checkpoint.itemCount ? cache.previousRevisions.get(identity) : undefined
      return [identity, retainedRevision ?? renderItemRevision(item, messageRevisions, callRevisionParts)]
    })
  )
  const reconciled = reconcileRenderItems(cache.previousItems, cache.previousRevisions, pruned, nextRevisions)
  cache.previousItems = reconciled
  cache.previousRevisions = nextRevisions
  cache.messageSequence = sequence
  cache.checkpoints = checkpoints
  cache.retiredToolUseIds = retiredFingerprint
  cache.lastDerivation = {
    reusedMessageCount: startIndex,
    rebuiltMessageCount: messages.length - startIndex,
    fullRebuild: startIndex === 0
  }
  return reconciled
}

export function collapseDismissedScopedEventTurns(
  messages: ChatMessageItem[],
  items: ChatRenderItem[],
  activeQuestionEventIds: ReadonlySet<number> = new Set()
): Array<ChatRenderItem | ChatScopedEventAuditItem> {
  const messagesByEvent = new Map<number, ChatMessageItem[]>()
  for (const message of messages) {
    const event = message.scoped_event_turn
    if (!event) continue
    messagesByEvent.set(event.id, [...(messagesByEvent.get(event.id) ?? []), message])
  }

  const collapsible = new Map<number, NonNullable<ChatMessageItem["scoped_event_turn"]>>()
  for (const [eventId, eventMessages] of messagesByEvent) {
    const event = eventMessages[0]?.scoped_event_turn
    if (!event || event.disposition !== "dismissed" || activeQuestionEventIds.has(eventId)) continue
    const hasAttentionArtifact = eventMessages.some(
      (message, index) =>
        Boolean(message.pending_action) || message.role === "assistant" || (message.role === "system" && index > 0) || messageRequiresOperatorAttention(message)
    )
    if (!hasAttentionArtifact) collapsible.set(eventId, event)
  }

  const itemEventId = (item: ChatRenderItem) => item.scoped_event_turn?.id
  const emitted = new Set<number>()
  const collapsed: Array<ChatRenderItem | ChatScopedEventAuditItem> = []
  for (const item of items) {
    const eventId = itemEventId(item)
    const event = eventId ? collapsible.get(eventId) : undefined
    if (!event) {
      collapsed.push(item)
      continue
    }
    if (emitted.has(event.id)) continue
    emitted.add(event.id)
    collapsed.push({ type: "scoped_event_audit", event, items: items.filter((candidate) => itemEventId(candidate) === event.id) })
  }
  return collapsed
}

function messageRequiresOperatorAttention(message: ChatMessageItem) {
  if (message.role === "system") {
    const tone = contentRecord(message.content)?.system_tone
    return tone === "warning" || tone === "error"
  }
  if (message.role === "tool_use") return message.tool_name === "ask_user_question" || message.tool_name === "ask_operator_question"
  if (message.role !== "tool_result") return false

  const content = contentRecord(message.content)
  return content?.is_error === true || structuredAttentionArtifact(content?.content ?? content?.result)
}

function structuredAttentionArtifact(value: unknown): boolean {
  if (Array.isArray(value)) return value.some(structuredAttentionArtifact)
  if (typeof value === "string") {
    const trimmed = value.trim()
    if (!trimmed.startsWith("{") && !trimmed.startsWith("[")) return false
    try {
      return structuredAttentionArtifact(JSON.parse(trimmed))
    } catch {
      // handled-error-expected: tool results may be ordinary prose beginning with punctuation that resembles JSON.
      return false
    }
  }
  if (!isPlainObject(value)) return false

  if (value.needs_attention === true || value.requires_attention === true || value.operator_action_required === true) return true
  if (typeof value.warning === "string" && value.warning.trim() !== "") return true
  if ((typeof value.warnings === "string" && value.warnings.trim() !== "") || (Array.isArray(value.warnings) && value.warnings.length > 0)) return true
  return Object.values(value).some(structuredAttentionArtifact)
}

function earliestChangedMessage(previous: Array<{ id: number; revision: string }>, next: Array<{ id: number; revision: string }>) {
  const sharedLength = Math.min(previous.length, next.length)
  for (let index = 0; index < sharedLength; index += 1) {
    if (previous[index].id !== next[index].id || previous[index].revision !== next[index].revision) return index
  }
  return sharedLength
}

function structurallyChanged(previous: Array<{ id: number; revision: string }>, next: Array<{ id: number; revision: string }>) {
  if (next.length < previous.length) return true
  const sharedLength = Math.min(previous.length, next.length)
  for (let index = 0; index < sharedLength; index += 1) {
    if (previous[index].id !== next[index].id) return true
  }
  return false
}

function latestCheckpoint(checkpoints: RenderCheckpoint[], changedIndex: number) {
  for (let index = checkpoints.length - 1; index >= 0; index -= 1) {
    if (checkpoints[index].messageCount <= changedIndex) return checkpoints[index]
  }
  return undefined
}

function deriveToolResult(content: unknown, rawResult: unknown, structured: boolean): CachedToolResult {
  const unboundedBody = structured ? fullResultBodyUnbounded(rawResult) : shortenWorkspacePaths(String(rawResult))
  return {
    content,
    rawResult,
    unboundedBody,
    body: structured ? fullResultBody(rawResult) : unboundedBody,
    parsed: parsedToolResult(rawResult, unboundedBody)
  }
}

function reconcileRenderItems(
  previous: ChatRenderItem[],
  previousRevisions: Map<string, string>,
  next: ChatRenderItem[],
  nextRevisions: Map<string, string>
): ChatRenderItem[] {
  const previousByKey = new Map(previous.map((item) => [renderIdentity(item), item]))
  return next.map((item) => {
    const identity = renderIdentity(item)
    const prior = previousByKey.get(identity)
    return prior && previousRevisions.get(identity) === nextRevisions.get(identity) ? prior : item
  })
}

function renderIdentity(item: ChatRenderItem): string {
  return item.type === "tool_group" ? `tool:${item.calls.map((call) => call.message_id).join(",")}` : `message:${item.id}`
}

function sourceMessageRevision(message: ChatMessageItem): string {
  if (message.entity_revision != null) return `${message.id}:${message.entity_revision}:${dynamicMessageRevision(message)}`
  let identity = legacyMessageIdentities.get(message)
  if (identity == null) {
    identity = nextLegacyMessageIdentity++
    legacyMessageIdentities.set(message, identity)
  }
  return `${message.id}:legacy:${identity}`
}

// Some visible fields are hydrated from associated records rather than the
// ChatMessage row itself, so the message's entity_revision does not move when
// (for example) a pending action settles or shell-command output arrives.
// Include those association-backed values in the revision without serializing
// the potentially multi-megabyte message/tool-result content.
function dynamicMessageRevision(message: ChatMessageItem): string {
  return JSON.stringify([message.pending_action, message.proposal, message.chat_shell_command, message.cross_chat_bridge, message.sender_user])
}

function renderItemRevision(item: ChatRenderItem, messageRevisions: Map<number, string>, callRevisionParts: Map<number, string[]>): string {
  if (item.type === "message") return messageRevisions.get(item.id) || `missing:${item.id}`
  return item.calls.map((call) => callRevision(call, callRevisionParts)).join("|")
}

function callRevision(call: ChatToolGroupCall, callRevisionParts: Map<number, string[]>): string {
  const own = callRevisionParts.get(call.message_id)?.join("+") || `missing:${call.message_id}`
  const nested = (call.nested || []).flatMap((group) => group.calls.map((nestedCall) => callRevision(nestedCall, callRevisionParts))).join(",")
  return nested ? `${own}[${nested}]` : own
}

function transcriptMetadata(messages: ChatMessageItem[]) {
  let totalCharacters = 0
  let largestMessage = 0
  let largestResult = 0
  for (const message of messages) {
    const messageSize = message.text?.length || 0
    totalCharacters += messageSize
    largestMessage = Math.max(largestMessage, messageSize)
    if (message.role === "tool_result") {
      const content = contentRecord(message.content)
      const result = content ? (content.content ?? content.result) : message.content
      const size = typeof result === "string" ? result.length : 0
      totalCharacters += size
      largestResult = Math.max(largestResult, size)
    }
  }
  return {
    loaded_message_count: messages.length,
    total_character_count: totalCharacters,
    largest_message_size: largestMessage,
    largest_result_size: largestResult,
    reused_prefix_message_count: 0,
    rebuilt_message_count: messages.length,
    full_rebuild: true
  }
}

function updateToolGroupState(group: ChatToolGroupItem) {
  const calls = group.calls
  const failed = calls.some((call) => call.result_error)
  const pendingSideEffect = calls.some((call) => !toolCallSettled(call) && !readOnlyTool(call.tool_name))
  const sideEffecting = calls.some((call) => sideEffectingTool(call.tool_name))
  group.prominent = failed || pendingSideEffect || sideEffecting
  group.collapsed_by_default = true
  group.outcome_label = failed ? "Failed" : calls.some((call) => !toolCallSettled(call)) ? "Running" : "Done"

  if (calls.length > 1 && calls.every((call) => readOnlyTool(call.tool_name))) {
    group.tool = "Inspection"
    group.summary_label = inspectionSummary(calls)
  } else if (calls.length > 1) {
    group.summary_label = `${calls[0]?.display_label || group.tool} (${calls.length})`
  } else {
    group.summary_label = calls[0]?.display_label || group.tool
  }
}

function toolCallSettled(call: ChatToolGroupCall) {
  return call.result_settled === true || call.result_error || call.result_body !== ""
}

function canJoinToolGroup(group: ChatToolGroupItem, nextToolName: string, nextToolLabel: string) {
  if (group.tool === nextToolLabel) return true
  return readOnlyTool(nextToolName) && group.calls.every((call) => readOnlyTool(call.tool_name))
}

function collapseSettledToolGroups(items: ChatRenderItem[]) {
  for (const item of items) {
    if (item.type !== "tool_group") continue
    collapseSettledToolGroup(item)
  }
}

function collapseSettledToolGroup(group: ChatToolGroupItem) {
  updateToolGroupState(group)

  for (const call of group.calls) {
    for (const nested of call.nested || []) collapseSettledToolGroup(nested)
  }
}

function pruneBenignDanglingToolGroups(items: ChatRenderItem[]): ChatRenderItem[] {
  return pruneBenignDanglingToolGroupsWithPrefixCounts(items).items
}

function pruneBenignDanglingToolGroupsWithPrefixCounts(items: ChatRenderItem[]) {
  const result: ChatRenderItem[] = []
  const retainedPrefixCounts = [0]

  for (const item of items) {
    if (item.type !== "tool_group") {
      result.push(item)
    } else {
      const pruned = pruneBenignDanglingToolGroup(item)
      if (pruned) result.push(pruned)
    }
    retainedPrefixCounts.push(result.length)
  }

  return { items: result, retainedPrefixCounts }
}

function pruneBenignDanglingToolGroup(group: ChatToolGroupItem): ChatToolGroupItem | null {
  const calls = group.calls
    .map((call) => ({
      ...call,
      nested: pruneBenignDanglingToolGroups(call.nested || []).filter((item): item is ChatToolGroupItem => item.type === "tool_group")
    }))
    .filter((call) => {
      if (!benignDanglingToolCall(call)) return true

      // Keep the parent wrapper if a nested agent/tool call still has meaningful
      // output; otherwise the synthetic dangling result is terminal bookkeeping.
      return (call.nested || []).length > 0
    })

  if (calls.length === 0) return null

  const pruned = { ...group, calls }
  updateToolGroupState(pruned)
  return pruned
}

function readOnlyTool(name: string) {
  return isReadOnlyToolName(name)
}

function sideEffectingTool(name: string) {
  return !readOnlyTool(name)
}

function inspectionSummary(calls: ChatToolGroupCall[]) {
  const count = calls.length
  const sourceText = count === 1 ? "source" : "sources"
  return count === 1 ? `Inspected ${sourceLabel(calls[0])}` : `Inspected ${count} ${sourceText}`
}

function sourceLabel(call: ChatToolGroupCall | undefined) {
  if (!call) return "source"
  return call.detail && call.detail !== NO_ARGUMENTS_SENTINEL ? call.detail : "source"
}

function resetLastGroup(message: ChatMessageItem, lastGroupByParentKey: Map<string, ChatToolGroupItem | null>) {
  const parentKey = message.parent_tool_use_id && lastGroupByParentKey.has(message.parent_tool_use_id) ? message.parent_tool_use_id : ROOT_KEY
  lastGroupByParentKey.set(parentKey, null)
}

function toolUseIdFor(message: ChatMessageItem) {
  const id = contentRecord(message.content)?.id
  return typeof id === "string" && id.length > 0 ? id : null
}

function toolResultRefIdFor(message: ChatMessageItem) {
  const id = contentRecord(message.content)?.tool_use_id
  return typeof id === "string" && id.length > 0 ? id : null
}

export function lastAssistantRenderedMessage(messages: ChatMessageItem[]) {
  const items = renderChatMessages(messages)
  for (let index = items.length - 1; index >= 0; index -= 1) {
    const item = items[index]
    if (item.type === "message" && item.role === "assistant") return item
  }

  return null
}

export function injectTemporalMarkers(items: ChatStreamItem[], timeZone = Intl.DateTimeFormat().resolvedOptions().timeZone): ChatStreamItem[] {
  const result: ChatStreamItem[] = []
  let lastMessageDate: Date | null = null

  for (const item of items) {
    const anchorCreatedAt =
      item.type === "scoped_event_audit" ? item.event.created_at : item.type === "message" && temporalAnchorRole(item.role) ? item.created_at : null
    if (anchorCreatedAt) {
      const messageDate = new Date(anchorCreatedAt)
      if (!Number.isNaN(messageDate.getTime())) {
        if (lastMessageDate === null || !sameLocalDay(messageDate, lastMessageDate, timeZone)) {
          result.push({
            type: "day_divider",
            date: anchorCreatedAt,
            label: dayDividerLabel(messageDate, timeZone)
          })
        }

        if (lastMessageDate === null || messageDate.getTime() - lastMessageDate.getTime() >= 5 * 60 * 1000) {
          result.push({
            type: "timestamp",
            time: new Intl.DateTimeFormat(intlLocale(), { timeZone: validTimeZone(timeZone), hour: "numeric", minute: "2-digit" }).format(messageDate),
            fullDatetime: new Intl.DateTimeFormat(intlLocale(), {
              timeZone: validTimeZone(timeZone),
              year: "numeric",
              month: "short",
              day: "numeric",
              hour: "numeric",
              minute: "2-digit",
              timeZoneName: "short"
            }).format(messageDate)
          })
        }

        lastMessageDate = messageDate
      }
    }

    result.push(item)
  }

  return result
}

export function temporalAnchorRole(role: ChatMessageItem["role"]) {
  return role === "user" || role === "assistant"
}

export function renderMessage(message: ChatMessageItem): ChatRenderItem | null {
  if (message.role === "system") {
    const system = systemMessage(message)
    if (system === null) return null

    return { ...message, system }
  }

  if (message.role === "tool_use" || message.role === "tool_result") {
    if (benignDanglingToolResultMessage(message)) return null

    return { ...message, tool: structuredTool(message) }
  }

  return message
}

export function groupableToolUse(message: ChatMessageItem) {
  return message.role === "tool_use" && Boolean(message.tool_name) && !message.proposal
}

export function groupableToolResult(message: ChatMessageItem) {
  return message.role === "tool_result" && !message.proposal
}

function benignDanglingToolCall(call: ChatToolGroupCall) {
  if (call.result_benign_cleanup === true) return true

  return call.result_error === true && legacyBenignDanglingText(call.result_body)
}

function benignDanglingToolResultMessage(message: ChatMessageItem) {
  if (message.role !== "tool_result") return false

  const content = contentRecord(message.content)
  if (content?.benign_cleanup === true) return true
  if (content?.is_error !== true) return false

  const rawResult = content.content ?? content.result ?? message.content ?? message.text
  return legacyBenignDanglingText(fullResultBodyUnbounded(rawResult))
}

// Only for rows written before ChatDanglingToolCallCloser stamped
// `benign_cleanup`, which is every transcript already in the database --
// dropping it would flood chat history with failed-looking tool cards, the
// very thing this suppression exists to prevent. New reasons must NOT be added
// here: they arrive with the flag set and the checks above see them. These two
// sentences are the only benign ones the closer has ever written.
const LEGACY_BENIGN_DANGLING = /^(?:Cancelled by operator|Agent turn ended) before this tool returned\.?$/i

function legacyBenignDanglingText(text: string) {
  return LEGACY_BENIGN_DANGLING.test(text.trim())
}
