export const lifecycleCommands = {
  start: 97,
  release_from_backlog: 98,
  move_to_backlog: 99,
  accept_triage: 100,
  reject_triage: 101,
  override_planned_execution: 102,
  run_again: 103,
  retry_implementation: 104,
  restart: 105,
  reset: 106,
  cancel: 107,
  file_question_fix: 108,
  dismiss_workflow: 109,
  stop_landing: 110,
  approve: 111,
  unapprove: 112,
  close_investigation: 113,
  reopen: 114,
  repair: 115,
  pause: 116,
  unpause: 117,
  open_in_local_mode: 118,
  cancel_local_mode: 119,
  open_in_coding_mode: 120,
  close: 540
} as const

export type LifecycleKey = keyof typeof lifecycleCommands

export function isLifecycleKey(value: string): value is LifecycleKey {
  return Object.hasOwn(lifecycleCommands, value)
}
