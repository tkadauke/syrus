import { ActionHost } from "../ActionHost"
import { useParams } from "react-router-dom"
import { IncidentDetail, IncidentList } from "../IncidentView"

export default function Incidents() {
  const { id } = useParams()
  return (
    <>
      <ActionHost />
      {id ? <IncidentDetail key={id} reference={id} /> : <IncidentList />}
    </>
  )
}
