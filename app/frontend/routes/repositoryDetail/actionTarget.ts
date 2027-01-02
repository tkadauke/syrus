import { useActionPublisher } from "../../actions/ActionScope"

export function useRepositoryTarget(repository?: { id: number; action_revision?: string }) {
  const revision = repository?.action_revision
  useActionPublisher(revision ? { current: { type: "repository", id: String(repository.id), revision } } : {})
}
