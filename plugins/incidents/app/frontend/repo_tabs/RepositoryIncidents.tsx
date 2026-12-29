import { useParams } from "react-router-dom"
import { IncidentList } from "../IncidentView"

export default function RepositoryIncidents() {
  const { repositoryId } = useParams()
  return repositoryId ? <IncidentList repositoryId={repositoryId} /> : null
}
