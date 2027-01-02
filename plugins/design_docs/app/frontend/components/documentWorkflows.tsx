import i18n from "i18next"
import { useState } from "react"
import { createChat, fetchNewChat } from "@app/api/chats"
import { Checkbox } from "@app/components/Checkbox"
import { Input } from "@app/components/Input"
import { Select } from "@app/components/Select"
import { Textarea } from "@app/components/Textarea"
import { Markdown } from "@app/lib/Markdown"
import { routePrefix, withRoutePrefix } from "@app/lib/routing"
import type { ActionInvocation, ActionResult } from "@app/pluginSdk"
import {
  acceptDesignDocSuggestion,
  createDesignDoc,
  createDesignDocComment,
  createDesignDocSuggestion,
  fetchDesignDoc,
  fetchDesignDocs,
  rejectDesignDocSuggestion,
  resolveDesignDocThread,
  updateDesignDoc,
  updateDesignDocPreferences,
  type ActionGuard,
  type DesignDocDetail
} from "../api/designDocs"
import { activeEditor, revision, sectionText } from "./documentContext"
import { actionDialog } from "./ActionDialog"
import { VersionComparison } from "./VersionComparison"

const t = i18n.getFixedT(null, "design_docs")
const completed: ActionResult = { status: "completed", invalidate: ["design_docs"] }
const field = (data: FormData, name: string) => String(data.get(name) ?? "")

function Preview({ initial }: { initial: string }) {
  const [text, setText] = useState(initial)
  return (
    <>
      <Textarea aria-label={t("markdown_editor")} rows={6} value={text} onChange={(event) => setText(event.target.value)} />
      <Markdown text={text} linkifySlugs={false} />
    </>
  )
}

function download(doc: DesignDocDetail) {
  const link = document.createElement("a")
  link.href = URL.createObjectURL(new Blob([doc.rendered_markdown], { type: "text/markdown;charset=utf-8" }))
  link.download = doc.display_id + ".md"
  link.click()
  window.setTimeout(() => URL.revokeObjectURL(link.href), 1000)
}

function create(request: ActionInvocation) {
  return actionDialog(request.signal, {
    title: t("actions.new"),
    submit: t("new_doc"),
    body: (
      <>
        <label>
          {t("aria_title_input")}
          <Input name="title" required />
        </label>
        <Textarea aria-label={t("markdown_editor")} name="markdown" defaultValue={t("new_doc_markdown")} rows={8} required />
      </>
    ),
    async save(form) {
      const { design_doc } = await createDesignDoc(
        { title: field(form, "title"), markdown: field(form, "markdown"), visibility: "private", state: "draft" },
        { action_account: request.context.account }
      )
      if (!request.signal.aborted) window.location.assign(routePrefix(request.context.route) + "/design_docs/" + design_doc.id)
      return completed
    }
  })
}

type Session = { request: ActionInvocation; doc: DesignDocDetail; guard: ActionGuard; child: string; title: string; target: string }
function stale(): never {
  throw new Error(t("actions.stale"))
}

async function write(session: Session, operation: () => Promise<unknown>) {
  const { doc, request } = session
  request.signal.throwIfAborted()
  if (activeEditor(String(doc.id))?.busy) stale()
  await operation()
  if (!request.signal.aborted && activeEditor(String(doc.id))) {
    const next = await fetchDesignDoc(doc.id)
    const editor = activeEditor(String(doc.id))
    if (!request.signal.aborted && editor && !editor.busy) editor.refresh(next.design_doc)
  }
  return completed
}

function editorSelection(doc: DesignDocDetail) {
  const editor = activeEditor(String(doc.id))
  if (editor && editor.draft !== doc.rendered_markdown) stale()
  return editor?.selection
}

function compose(session: Session, suggestion: boolean) {
  const { doc, request, guard, title, target } = session
  const selection = editorSelection(doc)
  const selected = suggestion && selection && selection.end > selection.start
  const start_offset = selected ? Array.from(doc.rendered_markdown.slice(0, selection.start)).length : 0
  const original_markdown = selected ? doc.rendered_markdown.slice(selection.start, selection.end) : doc.rendered_markdown
  const end_offset = start_offset + Array.from(original_markdown).length
  return actionDialog(request.signal, {
    title,
    target,
    submit: suggestion ? t("suggest_changes") : t("save"),
    body: <Textarea name="markdown" aria-label={t("markdown_editor")} rows={14} required defaultValue={original_markdown} />,
    save: (form) =>
      write(session, () =>
        suggestion
          ? createDesignDocSuggestion(doc.id, { start_offset, end_offset, original_markdown, proposed_markdown: field(form, "markdown") }, guard)
          : updateDesignDoc(doc.id, { markdown: field(form, "markdown"), base_revision: doc.canonical_revision, checkpoint: true }, guard)
      )
  })
}

function sectionFor({ doc, child }: Session) {
  return doc.sections?.find((section) => String(section.start_offset) === child) ?? stale()
}

async function chat(session: Session, jobs: boolean) {
  const { doc, title, target, request, guard } = session
  const section = jobs ? sectionFor(session) : null
  const { repositories } = await fetchNewChat()
  const linked = repositories.filter((repo) => doc.repositories.some((candidate) => candidate.id === repo.id))
  const reference = target + (section ? " · " + section.text + " [" + section.start_offset + ", " + section.end_offset + ")" : "")
  return actionDialog(request.signal, {
    title,
    target: reference,
    submit: t("actions.send"),
    body: (
      <>
        <label>
          {t("columns.repository")}
          <Select name="repository" defaultValue={linked.length === 1 ? String(linked[0].id) : ""}>
            <option value="">{t("actions.general")}</option>
            {repositories.map((repo) => (
              <option key={repo.id} value={repo.id}>
                {repo.slug}
              </option>
            ))}
          </Select>
        </label>
        {section && <Markdown text={sectionText(doc, section)} linkifySlugs={false} />}
        <Textarea name="message" aria-label={title} rows={5} required defaultValue={t(jobs ? "actions.propose" : "actions.prompt")} />
      </>
    ),
    async save(form) {
      const repositoryId = field(form, "repository")
      if (repositoryId && !repositories.some((repo) => String(repo.id) === repositoryId)) stale()
      await fetchDesignDoc(doc.id, guard)
      request.signal.throwIfAborted()
      const response = await createChat({
        repositoryId: repositoryId || null,
        text:
          reference +
          "\n" +
          field(form, "message") +
          (section
            ? "\n\n" +
              sectionText(doc, section)
                .split("\n")
                .map((line) => "> " + line)
                .join("\n")
            : "")
      })
      if (!request.signal.aborted) window.location.assign(withRoutePrefix(response.redirect_to, routePrefix(request.context.route)))
      return { status: "handoff" }
    }
  })
}

const workflows = {
  edit: (session) => compose(session, !session.doc.permissions.can_write_canonical),
  suggest: (session) => compose(session, true),
  preview: ({ request, title, target, doc }) =>
    actionDialog(request.signal, { title, target, body: <Preview initial={activeEditor(String(doc.id))?.draft ?? doc.rendered_markdown} /> }),
  compare: ({ request, title, target, doc }) => actionDialog(request.signal, { title, target, body: <VersionComparison doc={doc} /> }),
  comment: (session) => {
    const { doc, request, title, target, guard } = session
    const selection = editorSelection(doc)
    const selected_markdown = selection ? doc.rendered_markdown.slice(selection.start, selection.end) : ""
    const start_offset = Array.from(doc.rendered_markdown.slice(0, selection?.start ?? 0)).length
    const end_offset = start_offset + Array.from(selected_markdown).length
    return actionDialog(request.signal, {
      title,
      target,
      submit: title,
      body: (
        <>
          {selected_markdown && <blockquote>{selected_markdown}</blockquote>}
          <Textarea aria-label={t("comment")} name="body" rows={4} required />
        </>
      ),
      validate: (form) => (field(form, "body").trim() ? undefined : t("tool_empty_comment")),
      save: (form) => write(session, () => createDesignDocComment(doc.id, { body: field(form, "body"), start_offset, end_offset, selected_markdown }, guard))
    })
  },
  resolve: (session) => write(session, () => resolveDesignDocThread(session.doc.id, session.child, session.guard)),
  accept: (session) => write(session, () => acceptDesignDocSuggestion(session.doc.id, session.child, session.guard)),
  reject: (session) => write(session, () => rejectDesignDocSuggestion(session.doc.id, session.child, session.guard)),
  preferences: async ({ request, title, target, guard }) => {
    const { controls, preferences } = await fetchDesignDocs()
    return actionDialog(request.signal, {
      title,
      target,
      submit: t("save"),
      body: controls.columns.optional.map(({ key, title }) => (
        <Checkbox
          key={key}
          label={t("columns." + key, { defaultValue: title })}
          name="columns"
          value={key}
          defaultChecked={preferences.visible_columns.includes(key)}
        />
      )),
      async save(form) {
        const selected = form.getAll("columns").map(String)
        const visible_columns = [...new Set([...preferences.visible_columns.filter((key) => selected.includes(key)), ...selected])]
        await updateDesignDocPreferences({ visible_columns }, guard)
        return completed
      }
    })
  },
  copy: async (session) => {
    const section = sectionFor(session)
    const url = new URL(routePrefix(session.request.context.route) + "/design_docs/" + session.doc.id, window.location.origin)
    url.searchParams.set("section", String(section.start_offset))
    url.searchParams.set("revision", revision(session.doc))
    await navigator.clipboard.writeText(url.href)
    return { status: "completed", message: t("actions.copied") }
  },
  jobs: (session) => chat(session, true),
  discuss: (session) => chat(session, false),
  export: async ({ doc }) => {
    download(doc)
    return { status: "completed" }
  }
} satisfies Record<string, (session: Session) => Promise<ActionResult>>

export type DocumentCommand = keyof typeof workflows | "new"
export async function runDocumentAction(key: DocumentCommand, request: ActionInvocation): Promise<ActionResult> {
  if (key === "new") return create(request)
  const [target] = request.targets
  const [id, child, extra] = target.id.split(":")
  if (extra !== undefined || (!child && target.type !== "design_doc")) stale()
  const [action_revision, ...record] = target.revision.split(":")
  if (!/^\d+$/.test(id) || (child && !/^\d+$/.test(child))) stale()
  if (child && (request.context.current?.id !== id || request.context.current.revision !== action_revision)) stale()
  const guard: ActionGuard = { action_account: request.context.account, action_doc_id: Number(id), action_revision }
  if (record.length) guard.record_revision = record.join(":")
  const { design_doc: doc } = await fetchDesignDoc(id, guard)
  request.signal.throwIfAborted()
  if (String(doc.id) !== id || revision(doc) !== action_revision) stale()
  return workflows[key]({
    request,
    doc,
    child,
    guard,
    title: t("actions." + key),
    target: doc.display_id + " · v" + doc.current_version_number + " · " + doc.title
  })
}
