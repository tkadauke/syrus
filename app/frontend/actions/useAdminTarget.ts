import { useActionPublisher } from "./ActionScope"

export function useAdminTarget(type: string, record?: { id: number; action_revision?: string }) {
  useActionPublisher(record?.action_revision ? { current: { type, id: String(record.id), revision: record.action_revision } } : {})
}
