import { useLayoutEffect } from "react"
import { useActionPublisher, type ActionTarget } from "@app/pluginSdk"
import type { DesignDocDetail, DocSection } from "../api/designDocs"

export function revision(doc: DesignDocDetail) {
  return `${doc.current_version_number ?? ""}-${doc.canonical_revision}`
}

export function sectionText(doc: DesignDocDetail, section: DocSection) {
  return Array.from(doc.rendered_markdown).slice(section.start_offset, section.end_offset).join("")
}

type Editor = {
  draft: string
  busy: boolean
  selection: { start: number; end: number }
  linkedSection?: DocSection
  refresh(doc: DesignDocDetail): void
}

// Form data stays local to the mounted editor, outside the shared action context.
const editors = new Map<string, Editor>()
export function activeEditor(id: string) {
  return editors.get(id)
}

export function useDocumentContext(doc: DesignDocDetail, editor: Editor, thread: number | null, suggestion: number | null) {
  const id = String(doc.id)
  const current = { type: "design_doc", id, revision: revision(doc) }
  const record = suggestion != null ? doc.suggestions.find((item) => item.id === suggestion) : doc.threads.find((item) => item.id === thread)
  const offset = Array.from(editor.draft.slice(0, editor.selection.start)).length
  const end = offset + Array.from(editor.draft.slice(editor.selection.start, editor.selection.end)).length
  const section =
    editor.selection.start === 0 && end === 0
      ? editor.linkedSection
      : editor.draft === doc.rendered_markdown &&
        doc.sections
          ?.slice()
          .reverse()
          .find((item) => item.start_offset <= offset && offset < item.end_offset && end <= item.end_offset)
  let focus: ActionTarget | undefined
  if (record?.action_revision) {
    focus = {
      type: suggestion != null ? "design_doc_suggestion" : "design_doc_thread",
      id: id + ":" + record.id,
      revision: current.revision + ":" + record.action_revision
    }
  } else if (section) {
    focus = { type: "design_doc_section", id: id + ":" + section.start_offset, revision: current.revision }
  }
  useActionPublisher({ current, focus })
  useLayoutEffect(() => {
    editors.set(id, editor)
    return () => {
      if (editors.get(id) === editor) editors.delete(id)
    }
  }, [id, editor])
}
