import { useEffect, useState } from "react"
import { Button } from "@app/components/Button"
import { Select } from "@app/components/Select"
import { useT } from "@app/hooks/useT"
import { fetchDesignDocVersions, fetchDesignDocVersionThreads, type DesignDocDetail, type DesignDocVersion } from "../api/designDocs"

function VersionPane({ doc, versions, initial }: { doc: DesignDocDetail; versions: DesignDocVersion[]; initial: string }) {
  const { t } = useT("design_docs")
  const [id, setId] = useState(initial)
  const [text, setText] = useState<string>()
  useEffect(() => {
    let active = true
    if (!id) setText(doc.rendered_markdown)
    else {
      setText(undefined)
      fetchDesignDocVersionThreads(doc.id, id).then(
        ({ version }) => {
          if (active) setText(version.visible_markdown ?? version.markdown)
        },
        () => {
          if (active) setText(t("error_load_doc"))
        }
      )
    }
    return () => {
      active = false
    }
  }, [doc, id, t])
  return (
    <div className="min-w-0 space-y-2">
      <Select aria-label={t("aria_version_selection")} value={id} onChange={(event) => setId(event.target.value)}>
        <option value="">{t("version_current", { number: doc.current_version_number })}</option>
        {versions.map((v) => (
          <option key={v.id} value={v.id}>
            v{v.version_number} · {v.actor?.name ?? v.actor_kind} {v.change_summary}
          </option>
        ))}
      </Select>
      <pre className="whitespace-pre-wrap break-words">{text ?? t("loading_doc")}</pre>
    </div>
  )
}

export function VersionComparison({ doc }: { doc: DesignDocDetail }) {
  const { t } = useT("design_docs")
  const [versions, setVersions] = useState<DesignDocVersion[]>()
  const [error, setError] = useState(false)
  const [page, setPage] = useState(1)
  const [more, setMore] = useState(false)
  useEffect(() => {
    let active = true
    fetchDesignDocVersions(doc.id, page).then(
      (result) => {
        if (!active) return
        setVersions((previous) => [...(previous ?? []), ...result.versions])
        setMore(page < result.pagination.total_pages)
      },
      () => {
        if (active) setError(true)
      }
    )
    return () => {
      active = false
    }
  }, [doc.id, page])
  if (error) return <p role="alert">{t("error_load_doc")}</p>
  if (!versions) return <p>{t("loading_doc")}</p>
  const previous = versions.find((v) => v.version_number !== doc.current_version_number)
  if (!previous) return <p>{t("actions.history")}</p>
  return (
    <div className="grid gap-4 sm:grid-cols-2">
      <VersionPane doc={doc} versions={versions} initial={String(previous.id)} />
      <VersionPane doc={doc} versions={versions} initial="" />
      {more && (
        <Button
          type="button"
          variant="secondary"
          onClick={() => {
            setMore(false)
            setPage(page + 1)
          }}
        >
          {t("actions.older")}
        </Button>
      )}
    </div>
  )
}
