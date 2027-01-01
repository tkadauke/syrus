import { deleteJson, getJson, patchJson, postJson } from "./client"
import type { AdminSmartFolderPayload } from "./adminSmartFolders"

export type SmartFolderRow = {
  id: number
  name: string
  position: number
  filter: Record<string, unknown>
}

type SmartFolderMutationPayload = {
  smart_folder?: SmartFolderRow
  deleted_id?: number
  message?: string
  redirect_to?: string
}

export type SmartFolderInput = {
  name: string
  position: number
  filter?: Record<string, unknown>
}

export type SmartFolderCreateInput = {
  name: string
  subjectType: string
  filter: Record<string, unknown>
}

export function updateSmartFolder(id: number, values: SmartFolderInput) {
  const { filter, ...smartFolder } = values

  return patchJson<SmartFolderMutationPayload>(`/api/v1/app/smart_folders/${id}`, {
    ...(filter === undefined ? {} : { filter: JSON.stringify(filter) }),
    smart_folder: smartFolder
  })
}

export function createSmartFolder(values: SmartFolderCreateInput) {
  return postJson<SmartFolderMutationPayload>("/api/v1/app/smart_folders", {
    filter: JSON.stringify(values.filter),
    subject_type: values.subjectType,
    smart_folder: { name: values.name }
  })
}

export function deleteSmartFolder(id: number) {
  return deleteJson<SmartFolderMutationPayload>(`/api/v1/app/smart_folders/${id}`)
}

export type SmartFolderNavigationPayload = AdminSmartFolderPayload & {
  filter: Record<string, unknown>
}

export function sidebarFolderQueryKey(pageId: string, search: string) {
  return ["sidebar", "smart_folders", pageId, search]
}

export function fetchSmartFolderNavigation(apiPath: string, search = "") {
  return getJson<SmartFolderNavigationPayload>(`${apiPath}${search}`)
}
