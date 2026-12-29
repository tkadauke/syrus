import { useMutation, useQueryClient } from "@tanstack/react-query"
import { postJson } from "../api/client"
import type { MergeTrainStatus, TrainRepair } from "../api/epics"
import { useConfirm } from "../hooks/useConfirm"
import { useT } from "../hooks/useT"
import { Button } from "./Button"

export function TrainRepairs({ status }: { status: MergeTrainStatus }) {
  const { t } = useT("jobs")
  const client = useQueryClient()
  const { confirm, dialog } = useConfirm()
  const repair = useMutation({
    mutationFn: async ({ operation, job_id }: TrainRepair) => {
      const path = `/api/v1/app/jobs/${job_id}/repair`
      const body = { operation, train_id: status.id }
      await postJson(path, { ...body, preview: true })
      if (
        await confirm({
          message: t(`${operation}_confirm`, { id: job_id }),
          confirmLabel: t(operation, { id: job_id }),
          destructive: operation === "eject_member"
        })
      ) {
        await postJson(path, body)
        await Promise.all(["jobs", "epics"].map((key) => client.invalidateQueries({ queryKey: [key] })))
      }
    }
  })

  return (
    <div className="mt-2 flex flex-wrap items-center gap-2">
      {status.repairs?.map((action) => (
        <Button key={action.operation} variant="secondary" disabled={repair.isPending} onClick={() => repair.mutate(action)}>
          {t(action.operation, { id: action.job_id })}
        </Button>
      ))}
      {repair.error && <span role="alert">{repair.error.message}</span>}
      {dialog}
    </div>
  )
}
