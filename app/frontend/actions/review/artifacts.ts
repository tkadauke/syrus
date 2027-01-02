import { getJson } from "../../api/client"
import type { JobRunArtifactsPayload } from "../../api/jobs"
import { copy } from "../providers/review"

export type Artifact = JobRunArtifactsPayload["artifact"]

export async function readArtifact(job: number, run: number, artifact: Artifact, signal: AbortSignal) {
  const path = `/api/v1/app/jobs/${job}/runs/${run}/artifacts?artifact=${artifact}&full=true&per=200`
  const read = async (page: number) => {
    const result = await getJson<JobRunArtifactsPayload>(path + "&page=" + page, { signal })
    signal.throwIfAborted()
    if (result.run_id !== run || result.job_id !== job || result.artifact !== artifact) throw new Error(copy("changed"))
    return result
  }
  const first = await read(1)
  if (artifact !== "transcript") {
    const diff = first[artifact]
    if (!diff || first[`${artifact}_truncated`]) throw new Error(copy("changed"))
    return diff
  }
  const logs = new Map((first.logs ?? []).map((row) => [row.id, row]))
  for (let page = 2; page <= (first.logs_total_pages ?? 1); page++) {
    const next = await read(page)
    if (next.logs_max_sequence !== first.logs_max_sequence) throw new Error(copy("changed"))
    for (const row of next.logs ?? []) logs.set(row.id, row)
  }
  if (!logs.size || logs.size !== first.logs_count) throw new Error(copy("changed"))
  return [...logs.values()]
    .sort((a, b) => a.sequence - b.sequence || a.id - b.id)
    .map((row) =>
      [row.chunk, row.tool_input && JSON.stringify(row.tool_input), row.tool_result_content && JSON.stringify(row.tool_result_content)]
        .filter(Boolean)
        .join("\n")
    )
    .join("\n")
}

export function download(run: number, artifact: Artifact, data: string) {
  const link = document.createElement("a")
  link.href = URL.createObjectURL(new Blob([data], { type: "text/plain;charset=utf-8" }))
  link.download = `RUN-${run}-${artifact}.${artifact === "transcript" ? "txt" : "diff"}`
  link.click()
  setTimeout(() => URL.revokeObjectURL(link.href), 1000)
}
