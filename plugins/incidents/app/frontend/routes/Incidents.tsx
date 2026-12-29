import { useParams } from "react-router-dom"
import { IncidentDetail, IncidentList } from "../IncidentView"

export default function Incidents() {
  const { id } = useParams()
  return id ? <IncidentDetail reference={id} /> : <IncidentList />
}
