import { useRef, useState } from "react"
import { useT } from "../../hooks/useT"
import { createDirectJob } from "../../api/directJobs"
import { jobSourceImageUrl, startJobDiscussionChat, type JobSourcePayload } from "../../api/jobs"
import { downloadFile, useJobActions } from "./jobActions"
import { refOptionsFor } from "./sourceRefs"

function sourceOffset(root: HTMLElement, node: Node, offset: number, lines: string[]) {
  if (!root.contains(node)) return null
  const element = node instanceof Element ? node : node.parentElement
  const code = element?.closest("code,td:last-child")
  if (!code) return null
  const line = Number(code.closest("tr")?.dataset.line)
  const range = document.createRange()
  range.selectNodeContents(code)
  range.setEnd(node, offset)
  return range.toString().length + (line > 1 ? lines.slice(0, line - 1).join("\n").length + 1 : 0)
}

export function useSourceActions(payload: JobSourcePayload, compare: (base: string, head: string, path: string) => void) {
  const { t } = useT("jobs")
  const { file, resolved_sha: sha, job_id: jobId } = payload
  const root = useRef<HTMLDivElement>(null)
  const [selection, setSelection] = useState<{ file: typeof file; sha: typeof sha; start: number; end: number } | null>(null)
  const current = selection && selection.file === file && selection.sha === sha ? selection : null
  const text = file && current ? file.content.slice(current.start, current.end) : ""
  const fence = "`".repeat((text.match(/`+/g) ?? []).reduce((max, run) => Math.max(max, run.length + 1), 3))
  const markdown = `${file?.path} @ ${sha}\n\n${fence}\n${text}\n${fence}`
  function capture() {
    const selected = window.getSelection()
    if (!file || !root.current || selected?.rangeCount !== 1 || selected.isCollapsed) return setSelection(null)
    const range = selected.getRangeAt(0)
    const lines = file.content.split("\n")
    const start = sourceOffset(root.current, range.startContainer, range.startOffset, lines)
    const end = sourceOffset(root.current, range.endContainer, range.endOffset, lines)
    setSelection(start !== null && end !== null && end > start ? { file, sha, start, end } : null)
  }
  const copy = (value: string) => ({ run: () => navigator.clipboard.writeText(value) })
  const refs = refOptionsFor(payload).filter((option) => option.value !== sha && option.value !== payload.selected_ref)
  useJobActions("source", jobId, file && sha && !payload.source_error && !payload.file_error && [file.path, sha, current?.start, current?.end, refs], {
    copyPath: file && copy(file.path),
    copyText: !!text && copy(text),
    markdown: !!text && copy(markdown),
    discuss: !!text && {
      disabled: markdown.length > 4000 ? t("workspaceActions.shorter") : undefined,
      run: async (draftNote, { signal }) => {
        const result = await startJobDiscussionChat(jobId, { context: markdown, draftNote })
        if (!signal.aborted) window.location.assign(result.redirect_to)
      }
    },
    createJob: !!text && {
      run: async (title, { signal }) => {
        const result = await createDirectJob({
          repositoryId: String(payload.repository.id),
          agentProvider: "",
          model: "",
          effortLevel: "",
          questionEagerness: null,
          epicId: "",
          title,
          prompt: title + "\n\n" + markdown,
          priority: "",
          createMore: false,
          files: []
        })
        if (!signal.aborted) window.location.assign(result.redirect_to)
      }
    },
    download: file && { run: () => downloadFile(jobSourceImageUrl(jobId, sha!, file.path), file.name) },
    compare:
      file && sha
        ? {
            choices: refs.map(({ value, label }) => ({ id: value, type: "revision", revision: sha, label })),
            disabled: refs.length ? undefined : t("workspaceActions.noRevision"),
            run: (value) => {
              if (!refs.some((option) => option.value === value)) throw new TypeError(t("workspaceActions.noRevision"))
              compare(value, sha, file.path)
            }
          }
        : false
  })
  return { ref: root, onPointerDown: () => setSelection(null), onMouseUp: capture, onKeyUp: capture, onTouchEnd: capture }
}
