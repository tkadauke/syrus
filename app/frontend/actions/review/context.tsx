import { createContext, useContext, useState, type ReactNode } from "react"
import { useActionPublisher } from "../ActionScope"
import type { Target } from "../types"
import type { JobRecord, JobRun, JobStep } from "../../api/jobs"

const Focus = createContext<{ selected?: string; select: (id: string) => void }>({ select: () => {} })

export function ReviewContext({ job, children }: { job: JobRecord; children: ReactNode }) {
  const [selected, select] = useState<string>()
  useActionPublisher(job.review_action_revision ? { current: { type: "job", id: String(job.id), revision: job.review_action_revision } } : {})
  return <Focus.Provider value={{ selected, select }}>{children}</Focus.Provider>
}

export function useRunFocus(job: JobRecord, step: JobStep, run?: JobRun, source = "run") {
  const revision = job.review_action_revision
  return useReviewFocus("run", run?.id, revision && run && [revision, run.entity_revision, step.id, step.entity_revision].join(":"), source)
}

export function useReviewFocus(type: string, id: number | undefined, revision?: string, source = type) {
  const { selected, select } = useContext(Focus)
  const key = source + id
  const focus: Target | undefined = selected === key && id && revision ? { type, id: String(id), revision } : undefined
  useActionPublisher(focus ? { focus } : {})
  return { onFocusCapture: () => select(key), onClickCapture: () => select(key) }
}
