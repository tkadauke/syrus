import { RelativeTimestamp } from "../components/RelativeTimestamp"
import { routePrefix } from "../lib/routing"
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query"
import type { FormEvent, ReactNode } from "react"
import { useState } from "react"
import { Link, useLocation, useParams } from "react-router-dom"
import { NoticeToast } from "../components/NoticeToast"
import {
  createRepositoryDocument,
  deleteRepositoryDocument,
  fetchRepositoryDocument,
  fetchRepositoryDocuments,
  type RepositoryDocument,
  type RepositoryDocumentInput,
  type RepositoryDocumentsPayload
} from "../api/repositoryDocuments"
import { REPOSITORY_DOCUMENT_ACCEPTED_FILE_CONTENT_TYPES } from "../api/repositoryDocuments"
import { RepositoryPageShell } from "../components/RepositoryPageShell"
import { PageHeading, SectionHeading } from "../components/Heading"
import { useT } from "../hooks/useT"
import { PanelMessage } from "../components/PanelMessage"
import { Form } from "../components/ui"
import { errorMessage } from "../lib/errorMessage"
import { formatBytes } from "../lib/format"
import { useConfirm } from "../hooks/useConfirm"
import { DocumentPreviewModal, isPreviewableContentType } from "../components/DocumentPreviewModal"

export function RepositoryDocumentsRoute() {
  const { t } = useT("settings")
  const location = useLocation()
  const params = useParams()
  const repositoryId = params.repositoryId || ""
  const documentId = params.documentId
  const page = Math.max(Number(new URLSearchParams(location.search).get("page")) || 1, 1)
  const prefix = routePrefix(location.pathname)
  const valid = /^[1-9]\d*$/.test(repositoryId) && (!documentId || /^[1-9]\d*$/.test(documentId))
  const documents = useQuery({
    queryKey: ["repositories", repositoryId, "documents", documentId ?? page],
    queryFn: async () => {
      if (!documentId) return fetchRepositoryDocuments(repositoryId, page)
      const { repository, document } = await fetchRepositoryDocument(repositoryId, documentId)
      return { repository, documents: [document], can_write: false, pagination: { page: 1, per_page: 1, total: 1, total_pages: 1 } }
    },
    enabled: valid,
    ...(documentId ? { refetchOnMount: "always" as const, retry: false } : {})
  })
  const loading = documents.isPending || (documentId && !documents.isFetchedAfterMount)
  const payload = valid && !loading && !documents.isError ? documents.data : undefined

  return (
    <RepositoryPageShell
      activeTab="documents"
      ariaLabel={t("aria_repo_documents")}
      heading={
        payload ? (
          <PageHeading mono>
            <Link className="hover:underline" to={`${prefix}${payload.repository.repository_path}`}>
              {payload.repository.slug}
            </Link>
          </PageHeading>
        ) : null
      }
      prefix={prefix}
    >
      {valid && loading ? <PanelMessage>{t("repository_documents.loading")}</PanelMessage> : null}
      {!valid || documents.isError ? (
        <PanelMessage tone="error">{documentId ? t("repository_documents.unavailable") : t("repository_documents.unable_to_load")}</PanelMessage>
      ) : null}
      {payload ? <RepositoryDocumentsView key={`${repositoryId}:${documentId ?? ""}`} payload={payload} prefix={prefix} /> : null}
    </RepositoryPageShell>
  )
}

function RepositoryDocumentsView({ payload, prefix }: { payload: RepositoryDocumentsPayload; prefix: string }) {
  const { t } = useT("settings")
  const operation = new URLSearchParams(useLocation().search).get("operation")
  const { confirm, dialog } = useConfirm()
  const queryClient = useQueryClient()
  const [notice, setNotice] = useState<string | null>(payload.message || null)
  const [previewDocument, setPreviewDocument] = useState<RepositoryDocument | null>(null)
  const queryKey = ["repositories", String(payload.repository.id), "documents", payload.pagination.page] as const
  const destroy = useMutation({
    mutationFn: (document: RepositoryDocument) => deleteRepositoryDocument(document.id),
    onSuccess: (updated) => {
      queryClient.setQueryData<RepositoryDocumentsPayload>(queryKey, (current) =>
        current
          ? {
              ...current,
              documents: current.documents.filter((row) => row.id !== updated.id),
              pagination: { ...current.pagination, total: current.pagination.total - 1 }
            }
          : current
      )
      setNotice(updated.message || t("repository_documents.removed"))
    }
  })

  function openDocument(document: RepositoryDocument) {
    if (!document.file_path) return
    if (isPreviewableContentType(document.content_type)) {
      setPreviewDocument(document)
    } else {
      window.open(document.file_path, "_blank", "noopener")
    }
  }

  return (
    <>
      <p className="text-sm text-gray-600 dark:text-gray-400">{t("repository_documents.description")}</p>

      <NoticeToast message={notice} onDismiss={() => setNotice(null)} />
      {destroy.isError ? <PanelMessage tone="error">{errorMessage(destroy.error, t("repository_documents.unable_to_delete"))}</PanelMessage> : null}

      {operation === "document" && !payload.can_write ? <PanelMessage>{t("repository_actions.stale")}</PanelMessage> : null}
      {operation !== "document" ? (
        <section className="rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900">
          <div className="border-b border-gray-200 dark:border-gray-700 px-4 py-3">
            <SectionHeading>{t("repository_documents.documentation")}</SectionHeading>
          </div>

          {payload.documents.length === 0 ? (
            <div className="m-4 rounded border border-dashed border-gray-300 dark:border-gray-600 px-4 py-8 text-center text-sm text-gray-600 dark:text-gray-400">
              {t("repository_documents.empty")}
            </div>
          ) : (
            <ul className="divide-y divide-gray-100 dark:divide-gray-800 px-4">
              {payload.documents.map((document) => (
                <li className="py-3" key={document.id}>
                  <div className="flex items-start gap-3">
                    <button
                      className="flex min-w-0 flex-1 items-start gap-3 rounded text-left hover:bg-gray-50 dark:hover:bg-gray-800"
                      onClick={() => openDocument(document)}
                      type="button"
                    >
                      <DocumentBadge document={document} />
                      <DocumentSummary document={document} />
                    </button>
                    {operation === "download" && document.file_path ? (
                      <a className="text-brand underline" download={document.filename || document.title} href={document.file_path}>
                        {t("repository_actions.download")}
                      </a>
                    ) : payload.can_write && operation !== "download" ? (
                      <button
                        className="shrink-0 rounded bg-gray-100 dark:bg-gray-800 px-2 py-1 text-xs font-medium text-gray-700 dark:text-gray-300 hover:bg-gray-200 dark:hover:bg-gray-700 disabled:text-gray-300 dark:disabled:text-gray-600"
                        disabled={destroy.isPending}
                        onClick={async () => {
                          if (await confirm({ message: [document.title, t("repository_documents.confirm_delete")].join(" · "), destructive: true }))
                            destroy.mutate(document)
                        }}
                        type="button"
                      >
                        {t("repository_documents.delete")}
                      </button>
                    ) : null}
                  </div>
                </li>
              ))}
            </ul>
          )}
        </section>
      ) : null}

      {operation !== "document" && payload.pagination.total_pages > 1 ? (
        <nav className="flex justify-end gap-2" aria-label={t("repository_documents.pagination_label")}>
          {payload.pagination.page > 1 ? (
            <Link to={`?page=${payload.pagination.page - 1}&operation=${encodeURIComponent(operation ?? "")}`}>{t("repository_documents.previous")}</Link>
          ) : null}
          {payload.pagination.page < payload.pagination.total_pages ? (
            <Link to={`?page=${payload.pagination.page + 1}&operation=${encodeURIComponent(operation ?? "")}`}>{t("repository_documents.next")}</Link>
          ) : null}
        </nav>
      ) : null}

      {payload.can_write && !operation?.match(/^(deleteDocument|download)$/) ? (
        <DocumentForms acceptedTypes={REPOSITORY_DOCUMENT_ACCEPTED_FILE_CONTENT_TYPES} onNotice={setNotice} payload={payload} />
      ) : null}
      {previewDocument && previewDocument.file_path ? (
        <DocumentPreviewModal
          file={{ title: previewDocument.title, rawUrl: previewDocument.file_path, contentType: previewDocument.content_type }}
          onClose={() => setPreviewDocument(null)}
        />
      ) : null}
      {dialog}
    </>
  )
}

function DocumentForms({
  payload,
  acceptedTypes,
  onNotice
}: {
  payload: RepositoryDocumentsPayload
  acceptedTypes: string[]
  onNotice: (message: string | null) => void
}) {
  const { t } = useT("settings")
  const queryClient = useQueryClient()
  const documentsQueryKey = ["repositories", String(payload.repository.id), "documents"] as const
  const [fileTitle, setFileTitle] = useState("")
  const [file, setFile] = useState<File | null>(null)
  const save = useMutation({
    mutationFn: (input: RepositoryDocumentInput) => createRepositoryDocument(payload.repository.id, input),
    onSuccess: (updated) => {
      void queryClient.invalidateQueries({ queryKey: documentsQueryKey })
      setFileTitle("")
      setFile(null)
      onNotice(updated.message || t("repository_documents.added"))
    }
  })

  function submitFile(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    onNotice(null)
    save.mutate({ kind: "file", title: fileTitle, file })
  }

  return (
    <section>
      {save.isError ? (
        <div>
          <PanelMessage tone="error">{errorMessage(save.error, t("repository_documents.unable_to_add"))}</PanelMessage>
        </div>
      ) : null}

      <form className="space-y-3 rounded border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-900 p-4" onSubmit={submitFile}>
        <SectionHeading>{t("repository_documents.upload_file")}</SectionHeading>
        <Field label={t("repository_documents.file_title")}>
          <Form.Input
            onChange={(event) => setFileTitle(event.target.value)}
            placeholder={t("repository_documents.placeholder_optional_filename")}
            type="text"
            value={fileTitle}
          />
        </Field>
        <Field label={t("repository_documents.file")}>
          <Form.Input accept={acceptedTypes.join(",")} onChange={(event) => setFile(event.currentTarget.files?.[0] || null)} required type="file" />
        </Field>
        <button className={primaryButton()} disabled={save.isPending} type="submit">
          {save.isPending ? <>{t("repository_documents.uploading")}</> : <>{t("repository_documents.upload")}</>}
        </button>
      </form>
    </section>
  )
}

function DocumentBadge({ document }: { document: RepositoryDocument }) {
  const { t } = useT("settings")
  let label = "DOC"
  if (document.content_type?.startsWith("image/")) label = "IMG"
  if (document.content_type === "application/pdf") label = "PDF"

  return (
    <div className="flex h-9 w-9 shrink-0 items-center justify-center rounded border border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-800 text-xs font-semibold text-gray-600 dark:text-gray-400">
      {label}
    </div>
  )
}

function DocumentSummary({ document }: { document: RepositoryDocument }) {
  const { t } = useT("settings")
  return (
    <div className="min-w-0 flex-1">
      <div className="break-words text-sm font-medium text-gray-900 dark:text-gray-100">{document.title}</div>
      <div className="mt-1 break-all text-xs text-gray-500 dark:text-gray-400">
        <span>
          {document.filename || <>{t("repository_documents.no_file_attached")}</>}
          {document.byte_size ? ` · ${formatBytes(document.byte_size)}` : ""}
        </span>
      </div>
      <div className="mt-1 text-xs text-gray-500 dark:text-gray-400">
        {document.uploaded_by || <>{t("repository_documents.unknown")}</>} · <RelativeTimestamp value={document.created_at} />
      </div>
    </div>
  )
}

function Field({ label, children }: { label: string; children: ReactNode }) {
  return (
    <Form.Field>
      <Form.Label>{label}</Form.Label>
      {children}
    </Form.Field>
  )
}

function primaryButton() {
  return "rounded bg-brand px-3 py-1.5 text-sm font-medium text-on-brand hover:opacity-90 disabled:cursor-not-allowed disabled:opacity-60"
}
