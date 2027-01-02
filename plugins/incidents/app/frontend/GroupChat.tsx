import { useActionPublisher } from "@app/pluginSdk"
import { useState } from "react"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import { Link } from "react-router-dom"
import { getJson, postJson } from "@app/api/client"
import { Checkbox } from "@app/components/Checkbox"
import { Button } from "@app/components/Button"
import { Select } from "@app/components/Select"
import { useT } from "@app/hooks/useT"

type Option = [number, string | null]
type Status = { group_id: number; title: string } | { groups: Option[]; members: Option[] }
type Page = { messages: { id: number; excerpt: string; images: Option[] }[]; next_before: number | null }
type Selection = { message_id: number; attachment_id?: number }
type Preview = { body: string; image?: string; readers: number; outside_chat: number; revision: string; destination: string }

function usePrivateData<T>(path: string) {
  return useQuery({
    queryKey: ["incidents", path],
    queryFn: ({ signal }) => getJson<T>(path, { signal }),
    gcTime: 0,
    retry: false,
    refetchInterval: 30000
  })
}

export function GroupChat({ reference }: { reference: string }) {
  const { t } = useT("incidents")
  const [open, setOpen] = useState(false)
  return (
    <details onToggle={(e) => setOpen(e.currentTarget.open)}>
      <summary className="cursor-pointer font-semibold">{t("groupChat")}</summary>
      {open && <ChatPanel key={reference} path={"/api/v1/app/incidents/" + reference + "/chat"} />}
    </details>
  )
}

export function ChatPanel({ path, connectOnly }: { path: string; connectOnly?: { close: () => void; reference: string } }) {
  const { t } = useT("incidents")
  const [confirmed, confirm] = useState(false)
  const [choice, setChoice] = useState("")
  const [selecting, setSelecting] = useState(false)
  const status = usePrivateData<Status>(path)
  const connect = useMutation({
    mutationFn: () => {
      const [field, id] = choice.split(":")
      return postJson(path, { [field]: Number(id), idempotency_key: crypto.randomUUID() })
    },
    onSuccess: connectOnly?.close,
    onSettled: async () => {
      await status.refetch()
    }
  })
  if (status.isError) return <p role="alert">{t("chatUnavailable")}</p>
  const data = status.data
  if (!data) return null
  if (connectOnly && "group_id" in data) return <p role="alert">{t("chatUnavailable")}</p>
  return (
    <div className="mt-3 space-y-3 text-sm">
      <p>{t("chatPrivacy")}</p>
      {"group_id" in data ? (
        <>
          <div className="flex flex-wrap items-center gap-3">
            <Link className="text-brand hover:underline" to={"/chats/" + data.group_id}>
              {t("groupChat")} #{data.group_id} {data.title}
            </Link>
            <Button onClick={() => setSelecting(!selecting)}>{t(selecting ? "cancel" : "selectChatEvidence")}</Button>
          </div>
          {selecting && <Picker path={path} close={() => setSelecting(false)} />}
        </>
      ) : !data.groups.length && !data.members.length ? (
        <p role="status">{t("commands.noGroups")}</p>
      ) : (
        <div className="flex flex-wrap items-center gap-2">
          <Select
            className="min-w-0 max-w-full"
            aria-label={t("groupChat")}
            value={choice}
            onChange={(e) => {
              confirm(false)
              setChoice(e.target.value)
            }}
          >
            <option value="">{t("commands.chooseGroup")}</option>
            <optgroup label={t("linkGroup")}>
              {data.groups.map(([id, name]) => (
                <option key={id} value={"group_id:" + id}>
                  #{id} {name}
                </option>
              ))}
            </optgroup>
            <optgroup label={t("newGroup")}>
              {data.members.map(([id, name]) => (
                <option key={id} value={"member_id:" + id}>
                  {name} (#{id})
                </option>
              ))}
            </optgroup>
          </Select>
          {connectOnly && choice && (
            <Checkbox
              label={t("commands.confirmChange", { reference: connectOnly.reference })}
              checked={confirmed}
              onChange={(event) => confirm(event.target.checked)}
            />
          )}
          <Button disabled={!choice || Boolean(connectOnly && !confirmed) || connect.isPending} onClick={() => connect.mutate()}>
            {t(choice.startsWith("member") ? "createGroup" : "linkGroup")}
          </Button>
          {connect.isError && <p role="alert">{t("chatUnavailable")}</p>}
        </div>
      )}
    </div>
  )
}

export function Picker({ path, close }: { path: string; close: () => void }) {
  const { t } = useT("incidents")
  const [before, setBefore] = useState<number | null>(null)
  const [selection, setSelection] = useState<Selection>()
  const { data, isError } = usePrivateData<Page>(path + "/messages" + (before ? "?before=" + before : ""))
  if (isError) return <p role="alert">{t("chatUnavailable")}</p>
  if (selection) return <Review path={path} selection={selection} close={close} />
  if (!data) return null
  return (
    <div className="max-h-80 overflow-y-auto">
      {!data.messages.length && <p>{t("noMessages")}</p>}
      {data.messages.map((row) => (
        <div key={row.id} className="space-y-2 border-b border-border py-2">
          {row.excerpt && (
            <Button onClick={() => setSelection({ message_id: row.id })}>
              #{row.id} · {t("previewEvidence")}
            </Button>
          )}
          <p className="break-words">{row.excerpt}</p>
          {row.images.map(([id, name]) => (
            <Button key={id} onClick={() => setSelection({ message_id: row.id, attachment_id: id })}>
              {t("previewEvidence")} · {name}
            </Button>
          ))}
        </div>
      ))}
      {before && <Button onClick={() => setBefore(null)}>{t("latest")}</Button>}
      {data.next_before && <Button onClick={() => setBefore(data.next_before)}>{t("olderMessages")}</Button>}
    </div>
  )
}

export function Review({ path, selection, close, expected }: { path: string; selection: Selection; close: () => void; expected?: string }) {
  const { t } = useT("incidents")
  const client = useQueryClient()
  const preview = useQuery({
    queryKey: ["incident-chat-preview", path, selection, expected],
    queryFn: () => postJson<Preview>(path + "/preview", selection),
    gcTime: 0,
    retry: false,
    refetchOnWindowFocus: false
  })
  const promote = useMutation({
    mutationFn: (revision: string) => postJson(path + "/promote", { ...selection, confirmed: true, revision }),
    onSuccess: () => {
      close()
      void client.invalidateQueries({ queryKey: ["incidents"] })
    }
  })
  const value = preview.data
  useActionPublisher(
    value && !expected && !preview.isError && !promote.isError
      ? {
          focus: {
            type: "incidentMessage",
            id: [value.destination, selection.message_id, selection.attachment_id].filter(Boolean).join(":"),
            revision: value.revision
          }
        }
      : {}
  )
  if (preview.isError || promote.isError || (expected && value && value.revision !== expected)) return <p role="alert">{t("chatUnavailable")}</p>
  const item = preview.data
  if (!item) return null
  return (
    <div className="space-y-3 rounded border border-border p-3">
      <p className="whitespace-pre-wrap break-words">{item.body}</p>
      {item.image && <img className="h-auto max-w-full" src={item.image} alt={t("previewEvidence")} />}
      <p className="font-medium">{t("shareAudience", { destination: item.destination, count: item.readers, outside: item.outside_chat })}</p>
      <Button disabled={promote.isPending} onClick={() => promote.mutate(item.revision)}>
        {t("confirmShare")}
      </Button>
    </div>
  )
}
