import type { Target } from "../../actions/types"

// Missing versions must never turn a partial selection into a smaller operation.
export function actionTarget(type: string, record?: { id: number; entity_revision?: number; updated_at?: string | null }): Target | undefined {
  const revision = record?.entity_revision ?? record?.updated_at
  if (!record || revision == null || revision === "") return
  return { type, id: String(record.id), revision: String(revision) }
}
