import { GoToIcon, type GoToIconName } from "../../components/goto/icons"
import { ColumnsIcon } from "../../components/ColumnsIcon"

const symbols: Record<string, GoToIconName> = {
  kanban: "grid",
  select_all: "job",
  clear_selection: "grid",
  copy_link: "doc",
  refresh: "pulse",
  save_folder: "folder",
  edit_folder: "folder",
  delete_folder: "folder",
  clear_filters: "search",
  retry: "queue",
  retry_provider: "queue",
  release_from_backlog: "queue",
  move_to_backlog: "clock",
  pause: "clock",
  unpause: "queue",
  review_approve: "review",
  commit_review_approval: "review",
  add_to_epic: "epic",
  export_selection: "doc",
  copy_identifiers: "doc",
  set_priority: "star",
  apply_tag: "star"
}

export function actionIcon(key: string, fallback?: GoToIconName) {
  const name = symbols[key] ?? fallback
  if (!name) return ColumnsIcon
  return function DashboardActionIcon({ className }: { className?: string }) {
    return <GoToIcon name={name} className={className} />
  }
}
