import { useMutation, useQueryClient } from "@tanstack/react-query"
import type { ReactNode } from "react"
import { useNavigate } from "react-router-dom"
import {
  deleteJobCommand,
  isApprovalRetryableError,
  patchJobCommand,
  postJobCommand,
  type JobCommandPayload,
  type JobDetailPayload
} from "../../api/jobs"
import { buttonClass, type ButtonTone } from "../../lib/buttonClasses"
import { scheduleJobDetailInvalidation } from "../../lib/appEvents"
import { useConfirm } from "../../hooks/useConfirm"
import type { JobDetailQueryKey, JobWorkflowsQueryKey } from "./queryKeys"
import type { NoticeToastTone } from "../../components/NoticeToast"
import { errorMessage } from "../../lib/errorMessage"
import { useT } from "../../hooks/useT"
import { invalidateJobSurfaces } from "../../lib/jobQueryInvalidation"

// Shared Job-command spine extracted from JobDetail.tsx: the mutation hook that
// POST/PATCH/DELETEs a Job command and invalidates the relevant queries, the
// CommandInput shape it accepts, and the CommandButton that fires one. Kept in a
// leaf module so both JobDetail.tsx and the workflow/step/run subcomponents can
// import it without a circular dependency back through the route file.

export type CommandInput =
  | { method: "post"; path: string; body?: unknown; confirm?: string }
  | { method: "patch"; path: string; body?: unknown; confirm?: string }
  | { method: "delete"; path: string; confirm?: string }

type CancelledCommand = { cancelled: true }

export function useJobCommand(
  jobId: number,
  queryKey: JobDetailQueryKey,
  workflowsQueryKey: JobWorkflowsQueryKey | undefined,
  onNotice: (message: string | null, tone?: NoticeToastTone) => void
) {
  const { t } = useT("jobs")
  const queryClient = useQueryClient()
  const navigate = useNavigate()
  const { confirm, dialog } = useConfirm()

  const mutation = useMutation({
    mutationFn: async (input: CommandInput): Promise<JobCommandPayload | CancelledCommand> => {
      if (input.confirm && !(await confirm({ message: input.confirm, destructive: true }))) return { cancelled: true }
      if (input.method === "delete") return deleteJobCommand(input.path)
      if (input.method === "patch") return patchJobCommand(input.path, input.body)
      return postJobCommand(input.path, input.body)
    },
    onSuccess: (payload) => {
      if ("cancelled" in payload) return
      if (payload.redirect_to) navigate(payload.redirect_to)
      onNotice(payload.message || null)
      // Apply whatever compact fields the command response carries. Lifecycle
      // commands intentionally omit actions and let the invalidation below
      // refresh policy-dependent controls; smaller mutations may still return
      // actions when the caller can patch them cheaply.
      // Guard on the response's job id: `restart` returns the newly created
      // replacement Job, not the one this hook/queryKey is bound to, so a
      // payload naming a different job must never be merged into this
      // Job's cache entry.
      const respondsForThisJob = payload.job === undefined || payload.job.id === jobId
      if (respondsForThisJob && (payload.job || payload.actions)) {
        queryClient.setQueryData<JobDetailPayload>(
          queryKey,
          (old) =>
            old && {
              ...old,
              job: payload.job ? { ...old.job, ...payload.job } : old.job,
              actions: payload.actions ?? old.actions
            }
        )
      }
      scheduleJobDetailInvalidation(queryClient, queryKey)
      if (workflowsQueryKey) scheduleJobDetailInvalidation(queryClient, workflowsQueryKey)
      invalidateJobSurfaces(queryClient, jobId)
    },
    onError: (error) => {
      onNotice(isApprovalRetryableError(error) ? t("approval_retryable") : errorMessage(error, t("command_error")), "error")
    }
  })

  return { ...mutation, confirm, dialog }
}

export type JobCommand = ReturnType<typeof useJobCommand>

// Every CommandButton on the Job page shares one mutation, so `command.isPending`
// is true whenever ANY command is running -- and because mutationFn awaits the
// confirm dialog, it stays true for as long as a dialog sits open. Disabling on
// it directly therefore disabled every other button on the page, which presents
// to an operator as "I clicked it and nothing happened" on a button that is
// fine. Disable only the button whose own command is in flight, identified by
// its path, since the in-flight variables are the input we were handed.
function commandPendingFor(command: JobCommand, input: CommandInput): boolean {
  if (!command.isPending) return false

  const inFlight = command.variables
  return inFlight === undefined || inFlight.path === input.path
}

export function CommandButton({
  children,
  command,
  input,
  role,
  tabIndex,
  tone = "primary"
}: {
  children: ReactNode
  command: JobCommand
  input: CommandInput
  role?: "menuitem"
  tabIndex?: number
  tone?: ButtonTone
}) {
  return (
    <button
      className={buttonClass(tone)}
      disabled={commandPendingFor(command, input)}
      onClick={() => command.mutate(input)}
      role={role}
      tabIndex={tabIndex}
      type="button"
    >
      {children}
    </button>
  )
}
