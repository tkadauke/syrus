import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { afterEach, describe, expect, it, vi } from "vitest"
import { MemoryRouter, Route, Routes, useLocation, useParams } from "react-router-dom"
import { ActionScope, useActionContext } from "@app/actions/ActionScope"
import { jsonResponse } from "@app/testSupport"
import { setSlugReferenceRegistryForTests, type SlugReferenceRegistryEntry } from "@app/lib/slugReferenceRegistry"
import { applyAppEvent } from "@app/lib/appEvents"
import { DesignDocsSurface, wysiwygHtmlToMarkdown } from "./DesignDocsSurface"
import type { DesignDocSummary } from "../api/designDocs"

const repositoryTabs = {
  tabs: [
    {
      id: "design_docs.repository",
      key: "design_docs.repository",
      label: "Design Docs",
      path: "/repositories/10/design_docs",
      paths: ["/repositories/10/design_docs"],
      order: 0
    },
    { id: "overview", key: "overview", label: "Overview", path: "/repositories/10", paths: ["/repositories/10"], order: 1 }
  ]
}

const originalMatchMedia = Object.getOwnPropertyDescriptor(window, "matchMedia")

function registryEntry(overrides: Partial<SlugReferenceRegistryEntry> & Pick<SlugReferenceRegistryEntry, "prefix" | "type">): SlugReferenceRegistryEntry {
  return {
    displayLabel: overrides.prefix,
    copyable: true,
    linkable: true,
    previewAvailable: true,
    linkifiesGeneratedText: true,
    hrefTemplate: `/${overrides.type}s/:id`,
    mobileInteractionHints: { tap: "open", long_press: "copy" },
    pluginPreviewComponent: null,
    ...overrides
  }
}

const docDetail = {
  id: 1,
  display_id: "DOC-1",
  title: "Checkout design",
  visibility: "private",
  state: "draft",
  owner: { id: 1, name: "Owner", email_address: "owner@example.com" },
  collaborators: [{ id: 2, name: "Editor", email_address: "editor@example.com" }],
  repository_ids: [10],
  repositories: [{ id: 10, slug: "acme/widgets", repository_path: "/repositories/10" }],
  comments_count: 2,
  current_version_number: 1,
  origin_chat_session_id: 5,
  preview_text: "Alpha beta gamma",
  updated_at: "2026-08-29T12:00:00Z",
  created_at: "2026-08-29T11:00:00Z",
  markdown: "Alpha beta gamma",
  rendered_markdown: "Alpha beta gamma",
  canonical_revision: "revision-1",
  permissions: {
    can_write_canonical: true,
    can_suggest: true,
    can_review_suggestions: true,
    can_archive: true,
    can_unarchive: false
  },
  collaborator_ids: [2],
  pending_suggestions_count: 1,
  open_threads_count: 1,
  threads: [
    {
      id: 7,
      state: "open",
      anchor: {
        id: 20,
        anchor_key: "a",
        marker_id: "m1",
        anchor_kind: "range",
        status: "active",
        start_offset: 6,
        end_offset: 10,
        last_known_start_offset: 6,
        last_known_end_offset: 10,
        selected_markdown: "beta",
        selected_text: "beta",
        prefix_context: null,
        suffix_context: null
      },
      opened_by: { id: 2, name: "Editor", email_address: "editor@example.com" },
      resolved_by: null,
      resolved_at: null,
      agent_run: {
        id: 4,
        status: "running",
        triggering_comment_id: 8,
        requested_by: { id: 2, name: "Editor", email_address: "editor@example.com" },
        agent_provider: "codex",
        base_version_id: 1,
        result_summary: null,
        error_message: null,
        started_at: "2026-08-29T12:02:00Z",
        finished_at: null,
        created_at: "2026-08-29T12:02:00Z",
        updated_at: "2026-08-29T12:02:00Z"
      },
      comments: [
        {
          id: 8,
          author_kind: "user",
          author: { id: 2, name: "Editor", email_address: "editor@example.com" },
          design_doc_agent_run_id: null,
          body: "Needs evidence",
          created_at: "2026-08-29T12:01:00Z",
          updated_at: "2026-08-29T12:01:00Z"
        }
      ],
      created_at: "2026-08-29T12:01:00Z",
      updated_at: "2026-08-29T12:01:00Z"
    },
    {
      id: 17,
      state: "open",
      anchor: {
        id: 21,
        anchor_key: "b",
        marker_id: "m2",
        anchor_kind: "range",
        status: "active",
        start_offset: 11,
        end_offset: 16,
        last_known_start_offset: 11,
        last_known_end_offset: 16,
        selected_markdown: "gamma",
        selected_text: "gamma",
        prefix_context: null,
        suffix_context: null
      },
      opened_by: { id: 2, name: "Editor", email_address: "editor@example.com" },
      resolved_by: null,
      resolved_at: null,
      agent_run: null,
      comments: [
        {
          id: 18,
          author_kind: "user",
          author: { id: 2, name: "Editor", email_address: "editor@example.com" },
          design_doc_agent_run_id: null,
          body: "Why this wording?",
          created_at: "2026-08-29T12:02:30Z",
          updated_at: "2026-08-29T12:02:30Z"
        }
      ],
      created_at: "2026-08-29T12:02:00Z",
      updated_at: "2026-08-29T12:02:30Z"
    }
  ],
  suggestions: [
    {
      id: 9,
      state: "pending",
      suggested_by_kind: "user",
      suggested_by: { id: 2, name: "Editor", email_address: "editor@example.com" },
      original_markdown: "gamma",
      suggested_markdown: "delta",
      proposed_markdown: "delta",
      change_type: "replace",
      render_mode: "inline",
      change_summary: "Use newer name",
      base_version_id: 1,
      design_doc_agent_run_id: null,
      provenance: {},
      conflict_reason: null,
      anchor: {
        id: 21,
        anchor_key: "b",
        marker_id: "m2",
        anchor_kind: "range",
        status: "active",
        start_offset: 11,
        end_offset: 16,
        last_known_start_offset: 11,
        last_known_end_offset: 16,
        selected_markdown: "gamma",
        selected_text: "gamma",
        prefix_context: null,
        suffix_context: null
      },
      thread: {
        id: 17,
        state: "open",
        anchor: {
          id: 21,
          anchor_key: "b",
          marker_id: "m2",
          anchor_kind: "range",
          status: "active",
          start_offset: 11,
          end_offset: 16,
          last_known_start_offset: 11,
          last_known_end_offset: 16,
          selected_markdown: "gamma",
          selected_text: "gamma",
          prefix_context: null,
          suffix_context: null
        },
        opened_by: { id: 2, name: "Editor", email_address: "editor@example.com" },
        resolved_by: null,
        resolved_at: null,
        agent_run: null,
        comments: [
          {
            id: 18,
            author_kind: "user",
            author: { id: 2, name: "Editor", email_address: "editor@example.com" },
            design_doc_agent_run_id: null,
            body: "Why this wording?",
            created_at: "2026-08-29T12:02:30Z",
            updated_at: "2026-08-29T12:02:30Z"
          }
        ],
        created_at: "2026-08-29T12:02:00Z",
        updated_at: "2026-08-29T12:02:30Z"
      },
      reviewed_by: null,
      reviewed_at: null,
      created_at: "2026-08-29T12:02:00Z"
    }
  ]
}

const secondDocDetail = {
  ...docDetail,
  id: 2,
  display_id: "DOC-2",
  title: "Billing design",
  repository_ids: [],
  repositories: [],
  collaborators: [],
  comments_count: 0,
  preview_text: "Second document body",
  markdown: "Second document body",
  rendered_markdown: "Second document body",
  collaborator_ids: [],
  pending_suggestions_count: 0,
  open_threads_count: 0,
  threads: [],
  suggestions: []
}

const reviewerDocDetail = {
  ...docDetail,
  id: 3,
  display_id: "DOC-3",
  permissions: {
    can_write_canonical: false,
    can_suggest: true,
    can_review_suggestions: false,
    can_archive: false,
    can_unarchive: false
  }
}

const archivedDocDetail = {
  ...docDetail,
  id: 5,
  display_id: "DOC-5",
  state: "archived",
  permissions: {
    can_write_canonical: false,
    can_suggest: false,
    can_review_suggestions: false,
    can_archive: false,
    can_unarchive: true
  }
}

const openQuestionsMarkdown = [
  "## Open Questions",
  "",
  "- Should nested .syrus.yml discovery be automatic or opt-in?",
  "- Should graders be first-class targets?",
  "- Should project ownership inherit from repository defaults?"
].join("\n")

const openQuestionsDocDetail = {
  ...docDetail,
  id: 4,
  display_id: "DOC-4",
  title: "Target Graphs",
  markdown: openQuestionsMarkdown,
  rendered_markdown: openQuestionsMarkdown,
  current_version_number: 13,
  canonical_revision: "open-questions-revision-1",
  pending_suggestions_count: 3,
  open_threads_count: 3,
  threads: [],
  suggestions: [
    {
      ...docDetail.suggestions[0],
      id: 31,
      original_markdown: "Should nested .syrus.yml discovery be automatic or opt-in?",
      suggested_markdown: "Nested .syrus.yml discovery should be automatic once a target graph exists.",
      proposed_markdown: "Nested .syrus.yml discovery should be automatic once a target graph exists.",
      change_summary: "Clarify nested config discovery",
      anchor: {
        ...docDetail.suggestions[0].anchor,
        id: 41,
        marker_id: "oq1",
        start_offset: openQuestionsMarkdown.indexOf("Should nested"),
        end_offset: openQuestionsMarkdown.indexOf("Should nested") + "Should nested .syrus.yml discovery be automatic or opt-in?".length,
        last_known_start_offset: openQuestionsMarkdown.indexOf("Should nested"),
        last_known_end_offset: openQuestionsMarkdown.indexOf("Should nested") + "Should nested .syrus.yml discovery be automatic or opt-in?".length,
        selected_markdown: "Should nested .syrus.yml discovery be automatic or opt-in?",
        selected_text: "Should nested .syrus.yml discovery be automatic or opt-in?"
      },
      thread: null
    },
    {
      ...docDetail.suggestions[0],
      id: 32,
      original_markdown: "Should graders be first-class targets?",
      suggested_markdown: "Graders should be first-class targets with explicit ownership.",
      proposed_markdown: "Graders should be first-class targets with explicit ownership.",
      change_summary: "Clarify grader target model",
      anchor: {
        ...docDetail.suggestions[0].anchor,
        id: 42,
        marker_id: "oq2",
        start_offset: openQuestionsMarkdown.indexOf("Should graders"),
        end_offset: openQuestionsMarkdown.indexOf("Should graders") + "Should graders be first-class targets?".length,
        last_known_start_offset: openQuestionsMarkdown.indexOf("Should graders"),
        last_known_end_offset: openQuestionsMarkdown.indexOf("Should graders") + "Should graders be first-class targets?".length,
        selected_markdown: "Should graders be first-class targets?",
        selected_text: "Should graders be first-class targets?"
      },
      thread: null
    },
    {
      ...docDetail.suggestions[0],
      id: 33,
      original_markdown: "Should project ownership inherit from repository defaults?",
      suggested_markdown: "Project ownership should start from repository defaults and allow per-target overrides.",
      proposed_markdown: "Project ownership should start from repository defaults and allow per-target overrides.",
      change_summary: "Clarify ownership defaults",
      anchor: {
        ...docDetail.suggestions[0].anchor,
        id: 43,
        marker_id: "oq3",
        start_offset: openQuestionsMarkdown.indexOf("Should project ownership"),
        end_offset: openQuestionsMarkdown.indexOf("Should project ownership") + "Should project ownership inherit from repository defaults?".length,
        last_known_start_offset: openQuestionsMarkdown.indexOf("Should project ownership"),
        last_known_end_offset: openQuestionsMarkdown.indexOf("Should project ownership") + "Should project ownership inherit from repository defaults?".length,
        selected_markdown: "Should project ownership inherit from repository defaults?",
        selected_text: "Should project ownership inherit from repository defaults?"
      },
      thread: null
    }
  ]
}

function renderSurface(path = "/design_docs") {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  return {
    ...render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={[path]}>
          <Routes>
            <Route path="/design_docs" element={<DesignDocsTestRoute />} />
            <Route path="/design_docs/:id" element={<DesignDocsTestRoute />} />
            <Route path="/repositories/:repositoryId/design_docs" element={<RepositoryDesignDocsTestRoute />} />
            <Route path="/repositories/:id" element={<LocationProbe />} />
            <Route
              path="/chats/:id"
              element={
                <DesignDocsSurface
                  chatId={237}
                  compact
                  designDocIds={[1]}
                  initialDesignDocId={1}
                  initialDesignDocs={[docDetail as DesignDocSummary]}
                  mode="chat"
                  repositoryId={10}
                />
              }
            />
            <Route
              path="/chats/:id/empty"
              element={<DesignDocsSurface chatId={237} compact designDocIds={[]} initialDesignDocs={[]} mode="chat" repositoryId={10} />}
            />
          </Routes>
        </MemoryRouter>
      </QueryClientProvider>
    ),
    client
  }
}

function DesignDocsTestRoute() {
  const params = useParams()

  return (
    <>
      <DesignDocsSurface mode={params.id ? "show" : "index"} />
      <LocationProbe />
    </>
  )
}

function RepositoryDesignDocsTestRoute() {
  return (
    <>
      <DesignDocsSurface mode="repository" repositoryId={10} />
      <LocationProbe />
    </>
  )
}

function LocationProbe() {
  const location = useLocation()
  return <output data-testid="location">{`${location.pathname}${location.search}`}</output>
}

function indexPayload(detail = docDetail) {
  return {
    active_smart_folder_id: null,
    filter: { and: [] },
    filter_schema: [
      { field: "repository_id", label: "Repository", bucket: "fk", operators: ["is", "is_not", "is_one_of", "is_none_of"], values: [], typeahead: true },
      { field: "owner_user_id", label: "Owner", bucket: "enum", operators: ["is", "is_not", "is_set", "is_unset"], values: [{ value: "me", label: "Me" }] },
      { field: "state", label: "State", bucket: "enum", operators: ["is", "is_not", "is_one_of", "is_none_of"], values: [{ value: "draft", label: "Draft" }] },
      {
        field: "visibility",
        label: "Visibility",
        bucket: "enum",
        operators: ["is", "is_not", "is_one_of", "is_none_of"],
        values: [{ value: "public", label: "Public" }]
      },
      { field: "updated_at", label: "Updated", bucket: "date", operators: ["before", "after", "between", "within_last", "more_than_ago"], values: [] }
    ],
    preferences: {
      visible_columns: ["title", "state", "repository", "owner", "collaborators", "comments", "latest_version", "updated_at", "actions"],
      raw: {}
    },
    sort: {
      column: "updated_at",
      direction: "desc"
    },
    controls: {
      columns: {
        required: [{ key: "title", title: "Title" }],
        optional: [
          { key: "state", title: "State" },
          { key: "repository", title: "Repository" },
          { key: "owner", title: "Owner" },
          { key: "collaborators", title: "Collaborators" },
          { key: "comments", title: "Comments" },
          { key: "latest_version", title: "Latest version" },
          { key: "updated_at", title: "Updated" },
          { key: "actions", title: "Actions" }
        ]
      }
    },
    smart_folders: [
      {
        id: 3,
        name: "My docs",
        i18n_key: "design_docs_mine",
        position: 0,
        kind: "builtin",
        subject_type: "design_doc",
        visibility: "always",
        count: 1,
        active: false,
        filter: { and: [{ field: "owner_user_id", op: "is", value: "me" }] },
        path: "/design_docs?smart_folder_id=3"
      },
      {
        id: 8,
        name: "Accepted docs",
        i18n_key: null,
        position: 1,
        kind: "user_defined",
        subject_type: "design_doc",
        visibility: "user_defined",
        count: 1,
        active: false,
        filter: { and: [{ field: "state", op: "is", value: "accepted" }] },
        path: "/design_docs?smart_folder_id=8"
      }
    ],
    design_docs: [detail, secondDocDetail]
  }
}

function dataTransfer() {
  return { dropEffect: "", effectAllowed: "", getData: vi.fn(), setData: vi.fn() }
}

function mockFetch(detail = docDetail) {
  return vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
    const url = new URL(String(input), "http://test.host")
    if (url.pathname === "/api/v1/app/repositories/10/plugin_tabs") return jsonResponse(repositoryTabs)
    if (url.pathname === "/api/v1/app/repositories") {
      return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
    }
    if (url.pathname === "/api/v1/app/design_docs" && (!init || init.method === undefined)) {
      return jsonResponse(indexPayload(detail))
    }
    if (url.pathname === "/api/v1/app/design_docs/preferences" && init?.method === "PATCH") {
      const payload = JSON.parse(String(init?.body ?? "{}"))
      return jsonResponse({
        message: "Design Docs preferences updated.",
        preferences: { visible_columns: payload.preferences?.visible_columns ?? [], raw: {} }
      })
    }
    if (url.pathname === "/api/v1/app/repositories/10/design_docs" && (!init || init.method === undefined)) {
      return jsonResponse({
        ...indexPayload(detail),
        repository: { id: 10, slug: "acme/widgets", repository_path: "/repositories/10" }
      })
    }
    if (url.pathname === "/api/v1/app/design_docs/1" && (!init || init.method === undefined)) {
      return jsonResponse({ design_doc: detail })
    }
    if (url.pathname === "/api/v1/app/design_docs/DOC-1" && (!init || init.method === undefined)) {
      return jsonResponse({ design_doc: detail })
    }
    if (url.pathname === "/api/v1/app/design_docs/1" && init?.method === "PATCH") {
      const payload = JSON.parse(String(init?.body ?? "{}"))
      const nextDetail = payload.design_doc?.state === "archived" ? { ...docDetail, state: "archived", permissions: archivedDocDetail.permissions } : docDetail
      return jsonResponse({ design_doc: nextDetail, mode: "canonical", message: "Design doc updated." })
    }
    if (url.pathname === "/api/v1/app/design_docs/2" && (!init || init.method === undefined)) {
      return jsonResponse({ design_doc: secondDocDetail })
    }
    if (url.pathname === "/api/v1/app/design_docs/3" && (!init || init.method === undefined)) {
      return jsonResponse({ design_doc: reviewerDocDetail })
    }
    if (url.pathname === "/api/v1/app/design_docs/3" && init?.method === "PATCH") {
      return jsonResponse({ design_doc: reviewerDocDetail, mode: "suggestion", message: "Suggestion created." })
    }
    if (url.pathname === "/api/v1/app/design_docs/4" && (!init || init.method === undefined)) {
      return jsonResponse({ design_doc: openQuestionsDocDetail })
    }
    if (url.pathname === "/api/v1/app/design_docs/4" && init?.method === "PATCH") {
      return jsonResponse({ design_doc: openQuestionsDocDetail, mode: "canonical", message: "Design doc updated." })
    }
    if (url.pathname === "/api/v1/app/design_docs/5" && (!init || init.method === undefined)) {
      return jsonResponse({ design_doc: archivedDocDetail })
    }
    if (url.pathname === "/api/v1/app/design_docs/5" && init?.method === "PATCH") {
      const payload = JSON.parse(String(init?.body ?? "{}"))
      const nextDetail =
        payload.design_doc?.state === "draft"
          ? {
              ...archivedDocDetail,
              state: "draft",
              permissions: docDetail.permissions
            }
          : archivedDocDetail
      return jsonResponse({ design_doc: nextDetail, mode: "canonical", message: "Design doc updated." })
    }
    if (url.pathname === "/api/v1/app/design_docs/3/suggestions") {
      return jsonResponse({ design_doc: reviewerDocDetail, suggestion: { ...docDetail.suggestions[0], id: 11 }, message: "Suggestion created." }, 201)
    }
    if (url.pathname === "/api/v1/app/design_docs/1/suggestions") {
      return jsonResponse({ design_doc: docDetail, suggestion: { ...docDetail.suggestions[0], id: 12 }, message: "Suggestion created." }, 201)
    }
    if (url.pathname === "/api/v1/app/design_docs/1/comments") {
      const payload = JSON.parse(String(init?.body ?? "{}"))
      if (payload.comment?.thread_id === 7) {
        const commentThread = {
          ...docDetail.threads[0],
          comments: [
            ...docDetail.threads[0].comments,
            {
              id: 10,
              author_kind: "user",
              author: docDetail.owner,
              design_doc_agent_run_id: null,
              body: "Follow up",
              created_at: "2026-08-29T12:03:00Z",
              updated_at: "2026-08-29T12:03:00Z"
            }
          ]
        }
        return jsonResponse(
          {
            design_doc: {
              ...docDetail,
              threads: [commentThread, docDetail.threads[1]]
            },
            message: "Comment created."
          },
          201
        )
      }
      if (payload.comment?.thread_id === 17) {
        const suggestionThread = {
          ...docDetail.threads[1],
          comments: [
            ...docDetail.threads[1].comments,
            {
              id: 19,
              author_kind: "user",
              author: docDetail.owner,
              design_doc_agent_run_id: null,
              body: "Agreed",
              created_at: "2026-08-29T12:04:00Z",
              updated_at: "2026-08-29T12:04:00Z"
            }
          ]
        }
        const suggestion = { ...docDetail.suggestions[0], thread: suggestionThread }
        return jsonResponse(
          {
            design_doc: {
              ...docDetail,
              threads: [docDetail.threads[0], suggestionThread],
              suggestions: [suggestion]
            },
            message: "Comment created."
          },
          201
        )
      }
      return jsonResponse({ design_doc: { ...docDetail, open_threads_count: 2 }, message: "Comment created." }, 201)
    }
    if (url.pathname === "/api/v1/app/design_docs/1/threads/7/resolve") {
      return jsonResponse({ thread: { ...docDetail.threads[0], state: "resolved" }, message: "Comment thread resolved." })
    }
    if (url.pathname === "/api/v1/app/design_docs/1/suggestions/9/accept") {
      return jsonResponse({
        design_doc: {
          ...docDetail,
          markdown: "Alpha beta delta",
          rendered_markdown: "Alpha beta delta",
          suggestions: [{ ...docDetail.suggestions[0], state: "accepted" }]
        },
        suggestion: { ...docDetail.suggestions[0], state: "accepted" },
        message: "Suggestion accepted."
      })
    }
    if (url.pathname === "/api/v1/app/design_docs/1/suggestions/9/reject") {
      return jsonResponse({
        design_doc: { ...docDetail, suggestions: [{ ...docDetail.suggestions[0], state: "rejected" }] },
        suggestion: { ...docDetail.suggestions[0], state: "rejected" },
        message: "Suggestion rejected."
      })
    }
    if (url.pathname === "/api/v1/app/design_docs/4/suggestions/31/accept") {
      return jsonResponse({
        design_doc: { ...openQuestionsDocDetail, suggestions: openQuestionsDocDetail.suggestions.slice(1) },
        suggestion: { ...openQuestionsDocDetail.suggestions[0], state: "accepted" },
        message: "Suggestion accepted."
      })
    }
    if (url.pathname === "/api/v1/app/design_docs/1/versions") {
      return jsonResponse({
        design_doc: docDetail,
        versions: [
          {
            id: 1,
            version_number: 1,
            markdown: "Historical body",
            actor_kind: "user",
            actor: docDetail.owner,
            change_summary: "Initial",
            metadata: {},
            created_at: "2026-08-29T12:00:00Z"
          }
        ]
      })
    }
    return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
  })
}

// Simulates a real mobile viewport by answering every `min-width` query
// (desktop-and-up breakpoints) with no match and every `max-width` query
// (mobile-and-down breakpoints, e.g. narrowView's own check) with a match --
// rather than hardcoding `matches: false` for every query regardless of
// direction, which happened to work for the min-width-only checks that
// predate narrowView but silently never simulates "narrow" for a max-width
// query.
function mockMobileViewport() {
  Object.defineProperty(window, "matchMedia", {
    configurable: true,
    writable: true,
    value: vi.fn((query: string) => ({
      matches: query.includes("max-width"),
      media: query,
      onchange: null,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
      addListener: vi.fn(),
      removeListener: vi.fn(),
      dispatchEvent: vi.fn()
    }))
  })
}

function docWithMarkdown(markdown: string, overrides: Partial<typeof docDetail> = {}) {
  return {
    ...docDetail,
    markdown,
    rendered_markdown: markdown,
    preview_text: markdown,
    threads: [],
    suggestions: [],
    open_threads_count: 0,
    pending_suggestions_count: 0,
    ...overrides
  }
}

function docWithSuggestion(markdown: string, proposedMarkdown: string, originalMarkdown = markdown) {
  return {
    ...docDetail,
    markdown,
    rendered_markdown: markdown,
    threads: [],
    open_threads_count: 0,
    suggestions: [
      {
        ...docDetail.suggestions[0],
        original_markdown: originalMarkdown,
        suggested_markdown: proposedMarkdown,
        proposed_markdown: proposedMarkdown,
        anchor: {
          ...docDetail.suggestions[0].anchor,
          start_offset: 0,
          end_offset: markdown.length,
          last_known_start_offset: 0,
          last_known_end_offset: markdown.length,
          selected_markdown: originalMarkdown,
          selected_text: originalMarkdown
        },
        thread: {
          ...docDetail.suggestions[0].thread,
          anchor: {
            ...docDetail.suggestions[0].thread.anchor,
            start_offset: 0,
            end_offset: markdown.length,
            last_known_start_offset: 0,
            last_known_end_offset: markdown.length,
            selected_markdown: originalMarkdown,
            selected_text: originalMarkdown
          }
        }
      }
    ]
  }
}

describe("DesignDocsSurface", () => {
  afterEach(() => {
    vi.useRealTimers()
    vi.restoreAllMocks()
    setSlugReferenceRegistryForTests(null)
    if (originalMatchMedia) {
      Object.defineProperty(window, "matchMedia", originalMatchMedia)
    } else {
      Reflect.deleteProperty(window, "matchMedia")
    }
  })

  it("opens the exact section from a copied link, including after Unicode text", async () => {
    const detail = { ...docWithMarkdown("🌱\n# Pricing\nDetails"), sections: [{ start_offset: 2, end_offset: 19, level: 1, text: "Pricing" }] }
    mockFetch(detail)
    renderSurface("/design_docs/1?section=2&revision=1-revision-1")
    const section = await screen.findByRole("region", { name: "Pricing" })
    expect(within(section).getByRole("heading", { name: "Pricing" })).toBeInTheDocument()
    expect(section).toHaveTextContent("Details")
    expect(section).not.toHaveTextContent("🌱")
  })

  it("warns when a copied section link has been superseded", async () => {
    mockFetch()
    renderSurface("/design_docs/1?section=0&revision=old")
    expect(await screen.findByText(/This link refers to a different revision/)).toBeInTheDocument()
  })

  it("refetches an open document and renders another actor's suggestion after a live event", async () => {
    const liveDetail = docWithMarkdown("Alpha beta")
    mockFetch(liveDetail)
    const { client } = renderSurface("/design_docs/1")

    expect(await screen.findByRole("textbox", { name: "Rich Text editor" })).toBeInTheDocument()
    expect(screen.queryByText("Owner-visible live suggestion")).not.toBeInTheDocument()

    liveDetail.suggestions = [
      {
        ...docDetail.suggestions[0],
        proposed_markdown: "Owner-visible live suggestion",
        suggested_markdown: "Owner-visible live suggestion"
      }
    ]
    liveDetail.pending_suggestions_count = 1

    await act(async () => {
      applyAppEvent(client, { type: "design_doc.updated", resource: "design_doc", id: 1, changed: ["suggestions"] })
    })

    expect(await screen.findByText("Owner-visible live suggestion")).toBeInTheDocument()
  })

  it("shows index filters on the list page, then navigates into a focused detail editor", async () => {
    mockFetch()
    renderSurface()

    expect(await screen.findByRole("heading", { name: "Design Docs" })).toBeInTheDocument()
    expect(await screen.findByTestId("design-docs-table")).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Title" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "State" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Repository" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Owner" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Collaborators" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Comments" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Latest version" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Updated" })).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Actions" })).toBeInTheDocument()
    expect(await screen.findByRole("link", { name: /DOC-1 Checkout design/ })).toBeInTheDocument()
    expect(screen.getByTestId("design-docs-filter-bar")).toBeInTheDocument()
    expect(await screen.findByRole("button", { name: /\+ Add filter/ })).toBeInTheDocument()
    expect(screen.queryByRole("combobox", { name: "Repository filter" })).not.toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Design Docs smart folders" })).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "Accepted docs 1" })).not.toBeInTheDocument()
    expect(screen.queryByText("Select a design doc to review or edit.")).not.toBeInTheDocument()
    fireEvent.click(await screen.findByRole("link", { name: /DOC-1 Checkout design/ }))

    expect(await screen.findByRole("textbox", { name: "Rich Text editor" })).toHaveTextContent("Alpha beta gamma")
    expect(screen.getByTestId("location")).toHaveTextContent("/design_docs/1")
    expect(screen.queryByTestId("design-docs-filter-bar")).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: /DOC-2 Billing design/ })).not.toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Design Docs smart folders" })).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "Accepted docs 1" })).not.toBeInTheDocument()
    expect(screen.getByText("Threads")).toBeInTheDocument()
    expect(screen.getByText("Use newer name")).toBeInTheDocument()
    expect(screen.queryByText("Suggestions")).not.toBeInTheDocument()
    expect(screen.getByRole("region", { name: "Design doc title bar" })).toBeInTheDocument()
    expect(screen.getByRole("combobox", { name: "Version selection" })).toBeInTheDocument()
    expect(screen.getByRole("toolbar", { name: "Formatting toolbar" })).toBeInTheDocument()
  })

  it("renders the list preview text with light markdown instead of literal markup", async () => {
    const markdownDetail = { ...docDetail, preview_text: "## Problem\nSee the **bold** part and the `raw` output." }
    mockFetch(markdownDetail)
    renderSurface()

    const preview = await screen.findByText(
      (_content, element) => element?.tagName === "P" && element.textContent === "Problem See the bold part and the raw output."
    )
    expect(preview).toBeInTheDocument()
    expect(preview.innerHTML).toContain("<strong>")
    expect(preview.innerHTML).toContain("<code>")
    expect(screen.queryByText(/##\s*Problem/)).not.toBeInTheDocument()
    expect(screen.queryByText(/\*\*bold\*\*/)).not.toBeInTheDocument()
  })

  it("renders the copyable doc slug inline before the clickable title, not as its own column", async () => {
    mockFetch()
    renderSurface()

    const row = await screen.findByRole("link", { name: /DOC-1 Checkout design/ })
    expect(screen.queryByRole("columnheader", { name: "DOC" })).not.toBeInTheDocument()

    const titleButton = within(row).getByRole("button", { name: "Checkout design" })
    const slugButton = within(row).getByRole("button", { name: "Copy DOC-1 to clipboard" })
    const titleCell = within(row).getByRole("cell", { name: /Checkout design/ })
    expect(within(titleCell).getByRole("button", { name: "Copy DOC-1 to clipboard" })).toBe(slugButton)

    // The slug sits immediately before the title button within the shared
    // title cell -- not merely present anywhere in the row.
    expect(slugButton.compareDocumentPosition(titleButton) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  })

  it("linkifies registered slug refs in design doc comments", async () => {
    setSlugReferenceRegistryForTests([
      registryEntry({ prefix: "JOB", type: "job", hrefTemplate: "/jobs/JOB-:id" }),
      registryEntry({ prefix: "DOC", type: "doc", hrefTemplate: "/design_docs/:id" })
    ])
    const detail = {
      ...docDetail,
      threads: [
        {
          ...docDetail.threads[0],
          comments: [
            {
              ...docDetail.threads[0].comments[0],
              body: "Compare JOB-42 with DOC-9."
            }
          ]
        }
      ],
      suggestions: []
    }
    mockFetch(detail)
    renderSurface("/design_docs/1")

    expect(await screen.findByRole("link", { name: "JOB-42" })).toHaveAttribute("href", "/jobs/JOB-42")
    expect(screen.getByRole("link", { name: "DOC-9" })).toHaveAttribute("href", "/design_docs/9")
  })

  it("links the repository column to the repo page instead of opening the doc", async () => {
    mockFetch()
    renderSurface()

    const table = await screen.findByTestId("design-docs-table")
    const repositoryLink = within(table).getByRole("link", { name: "acme/widgets" })
    expect(repositoryLink).toHaveAttribute("href", "/repositories/10")

    fireEvent.click(repositoryLink)

    expect(await screen.findByTestId("location")).toHaveTextContent("/repositories/10")
    expect(screen.queryByRole("textbox", { name: "Rich Text editor" })).not.toBeInTheDocument()
  })

  it("uses the standard repo-page-tab container width, not compact mode's bare spacing", async () => {
    mockFetch()
    renderSurface()

    const main = await screen.findByRole("main", { name: "Design docs" })
    expect(main.className).toContain("max-w-[96rem]")
    expect(main.className).not.toContain("max-w-[100rem]")
  })

  it("keeps the compact chat surface free of any page-container width class", async () => {
    mockFetch()
    renderSurface("/chats/237")

    expect(await screen.findByRole("link", { name: "Edit" })).toBeInTheDocument()
    const main = screen.getByRole("main", { name: "Design docs" })
    expect(main.className).not.toContain("max-w-")
  })

  it("locks a compact chat-tab design doc to read-only content with a Link-based Edit entry point to the full page", async () => {
    mockFetch()
    renderSurface("/chats/237")

    expect(await screen.findByRole("region", { name: "Design doc content" })).toHaveTextContent("Alpha beta gamma")
    expect(screen.queryByRole("toolbar", { name: "Formatting toolbar" })).not.toBeInTheDocument()
    expect(screen.queryByRole("textbox", { name: "Rich Text editor" })).not.toBeInTheDocument()
    expect(screen.queryByRole("textbox", { name: "Markdown editor" })).not.toBeInTheDocument()

    const editLink = screen.getByRole("link", { name: "Edit" })
    expect(editLink).toHaveAttribute("href", "/design_docs/1")
  })

  it("locks the design doc detail route to read-only content with an in-place Edit toggle on a narrow viewport", async () => {
    mockMobileViewport()
    mockFetch()
    renderSurface("/design_docs/1")

    expect(await screen.findByRole("region", { name: "Design doc content" })).toHaveTextContent("Alpha beta gamma")
    expect(screen.queryByRole("toolbar", { name: "Formatting toolbar" })).not.toBeInTheDocument()
    expect(screen.queryByRole("textbox", { name: "Rich Text editor" })).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "Edit" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Edit" }))

    expect(await screen.findByRole("toolbar", { name: "Formatting toolbar" })).toBeInTheDocument()
    expect(await screen.findByRole("textbox", { name: "Rich Text editor" })).toHaveTextContent("Alpha beta gamma")
    expect(screen.getByTestId("location")).toHaveTextContent("/design_docs/1")
  })

  it.each([
    ["compact chat", "/chats/237", false, "Accept"],
    ["compact chat", "/chats/237", false, "Reject"],
    ["narrow detail", "/design_docs/1", true, "Accept"],
    ["narrow detail", "/design_docs/1", true, "Reject"]
  ])("reviews from the persisted draft without autosaving when the Rich Text editor is absent in %s", async (_surface, path, narrow, decision) => {
    if (narrow) mockMobileViewport()
    const fetchSpy = mockFetch()
    renderSurface(path)

    expect(await screen.findByRole("region", { name: "Design doc content" })).toHaveTextContent("Alpha beta gamma")
    expect(screen.queryByRole("textbox", { name: "Rich Text editor" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "2 comments" }))
    fireEvent.click(screen.getByRole("button", { name: decision }))

    const endpoint = `/api/v1/app/design_docs/1/suggestions/9/${decision.toLowerCase()}`
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith(endpoint, expect.objectContaining({ method: "POST" })))
    expect(fetchSpy.mock.calls.some((call) => String(call[0]) === "/api/v1/app/design_docs/1" && call[1]?.method === "PATCH")).toBe(false)
    expect(screen.getByRole("region", { name: "Design doc content" })).toHaveTextContent(decision === "Accept" ? "Alpha beta delta" : "Alpha beta gamma")
  })

  it("insets the Design Docs title and subtitle from the top and sides on mobile", async () => {
    mockMobileViewport()
    mockFetch()
    renderSurface()

    const title = await screen.findByRole("heading", { name: "Design Docs" })
    const header = title.closest("header")
    expect(header).toContainElement(screen.getByText("Collaborative Markdown design documents."))
    expect(header).toHaveClass("max-md:px-4", "max-md:pt-4")
  })

  it("removes the full-page gutter from the mobile detail route while keeping document body padding", async () => {
    mockMobileViewport()
    mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByRole("region", { name: "Design doc content" })
    const main = screen.getByRole("main", { name: "Design docs" })
    const body = screen.getByTestId("design-doc-read-only-body")

    expect(main.className).toContain("p-0")
    expect(main.className).toContain("md:p-6")
    expect(main.className).not.toContain(" p-6")
    expect(body.className).toContain("p-4")
  })

  it("wraps Rich Text tables in the shared horizontal scroller", async () => {
    mockFetch(
      docWithMarkdown(
        [
          "| Shape | Execution | Isolation need |",
          "| --- | --- | --- |",
          "| MacBook, Electron + docker-compose | no containers | none (single user) |",
          "| k3s / Portainer | containers preferred | none (trusted team) |"
        ].join("\n")
      )
    )
    renderSurface("/design_docs/1")

    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const table = within(editor).getByRole("table")
    expect(table.closest(".chat-prose-table-wrap")).toBeInTheDocument()
    expect(screen.getByRole("columnheader", { name: "Shape" })).toBeInTheDocument()
  })

  it("wraps read-only mobile tables in the shared horizontal scroller", async () => {
    mockMobileViewport()
    mockFetch(
      docWithMarkdown(
        ["| Shape | Execution | Isolation need |", "| --- | --- | --- |", "| MacBook, Electron + docker-compose | no containers | none (single user) |"].join(
          "\n"
        )
      )
    )
    renderSurface("/design_docs/1")

    const body = await screen.findByRole("region", { name: "Design doc content" })
    const table = within(body).getByRole("table")
    expect(table.closest(".chat-prose-table-wrap")).toBeInTheDocument()
  })

  it("round-trips wrapped Rich Text tables back to Markdown", async () => {
    const fetchSpy = mockFetch(docWithMarkdown(["| Shape | Execution |", "| --- | --- |", "| MacBook | no containers |"].join("\n")))
    renderSurface("/design_docs/1")

    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    editor.innerHTML = [
      '<div class="chat-prose-table-wrap"><table><thead><tr><th>Shape</th><th>Execution</th></tr></thead><tbody>',
      "<tr><td>MacBook</td><td>no containers</td></tr>",
      "<tr><td>k3s</td><td>containers preferred</td></tr>",
      "</tbody></table></div>"
    ].join("")
    fireEvent.input(editor)

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1", expect.objectContaining({ method: "PATCH" })))
    const updateRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1" && call[1]?.method === "PATCH")
    expect(JSON.parse(String(updateRequest?.[1]?.body))).toMatchObject({
      design_doc: {
        markdown: "| Shape | Execution |\n| --- | --- |\n| MacBook | no containers |\n| k3s | containers preferred |"
      }
    })
  })

  it("renders soft-wrapped Markdown paragraph lines as flowing Rich Text while keeping source-offset highlights", async () => {
    const markdown = "first line\nsecond line"
    const selected = "second"
    const start = markdown.indexOf(selected)
    const thread = {
      ...docDetail.threads[0],
      id: 70,
      anchor: {
        ...docDetail.threads[0].anchor,
        start_offset: start,
        end_offset: start + selected.length,
        last_known_start_offset: start,
        last_known_end_offset: start + selected.length,
        selected_markdown: selected,
        selected_text: selected
      }
    }

    mockFetch(docWithMarkdown(markdown, { threads: [thread], open_threads_count: 1 }))
    renderSurface("/design_docs/1")

    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const paragraph = within(editor).getByRole("paragraph")
    expect(paragraph).toHaveTextContent("first line second line")
    expect(paragraph.querySelector("br")).toBeNull()
    expect(paragraph.querySelector("mark[data-thread-id='70']")).toHaveTextContent(selected)
  })

  it("renders soft-wrapped Markdown paragraph lines as flowing read-only content on narrow view", async () => {
    mockMobileViewport()
    mockFetch(docWithMarkdown("first line\nsecond line"))
    renderSurface("/design_docs/1")

    const body = await screen.findByRole("region", { name: "Design doc content" })
    const paragraph = within(body).getByRole("paragraph")
    expect(paragraph).toHaveTextContent("first line second line")
    expect(paragraph.querySelector("br")).toBeNull()
  })

  it("preserves explicit Markdown hard breaks in Rich Text paragraphs", async () => {
    const markdown = ["first line  ", "second line\\", "third line", "fourth line"].join("\n")
    mockFetch(docWithMarkdown(markdown))
    renderSurface("/design_docs/1")

    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const paragraph = within(editor).getByRole("paragraph")
    expect(paragraph.querySelectorAll("br")).toHaveLength(2)
    expect(paragraph).toHaveTextContent("first linesecond linethird line fourth line")
  })

  it("toggles the bottom-docked comment drawer between collapsed and expanded on a narrow viewport", async () => {
    mockMobileViewport()
    mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByRole("region", { name: "Design doc content" })
    const toggle = screen.getByRole("button", { name: "2 comments" })
    expect(toggle).toHaveAttribute("aria-expanded", "false")
    expect(screen.queryByText("Needs evidence")).not.toBeInTheDocument()
    expect(screen.queryByText("Use newer name")).not.toBeInTheDocument()

    fireEvent.click(toggle)

    expect(toggle).toHaveAttribute("aria-expanded", "true")
    expect(await screen.findByText("Needs evidence")).toBeInTheDocument()
    expect(screen.getByText("Use newer name")).toBeInTheDocument()

    fireEvent.click(toggle)

    expect(toggle).toHaveAttribute("aria-expanded", "false")
    expect(screen.queryByText("Needs evidence")).not.toBeInTheDocument()
  })

  it("opens the comment drawer to a thread when its highlighted anchor is clicked in the read-only body", async () => {
    mockMobileViewport()
    mockFetch()
    const scrollIntoViewSpy = vi.fn()
    HTMLElement.prototype.scrollIntoView = scrollIntoViewSpy as typeof HTMLElement.prototype.scrollIntoView

    try {
      renderSurface("/design_docs/1")

      const body = await screen.findByRole("region", { name: "Design doc content" })
      fireEvent.click(within(body).getByText("beta"))

      const toggle = await screen.findByRole("button", { name: "2 comments" })
      expect(toggle).toHaveAttribute("aria-expanded", "true")
      const card = (await screen.findByText("Needs evidence")).closest("[data-anchor-offset]")
      expect(card).toHaveClass("border-amber-400")
      // The card only mounts once the drawer opens (a render after the
      // click), so scrolling it into view within the drawer's own scroll
      // area has to be a later, separate effect from the one that scrolls
      // the in-document highlight -- it can't happen synchronously in the
      // click handler.
      await waitFor(() => expect(scrollIntoViewSpy).toHaveBeenCalledWith(expect.objectContaining({ block: "nearest" })))
    } finally {
      Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView")
    }
  })

  it("creates a new comment from a native text selection through the narrow-view drawer composer", async () => {
    const fetchSpy = mockFetch()
    mockMobileViewport()
    renderSurface("/design_docs/1")

    const body = await screen.findByRole("region", { name: "Design doc content" })
    const textNode = within(body).getByText("Alpha").firstChild!
    const range = document.createRange()
    range.setStart(textNode, 0)
    range.setEnd(textNode, 5)
    window.getSelection()?.removeAllRanges()
    window.getSelection()?.addRange(range)

    fireEvent.touchEnd(document)
    expect(screen.queryByRole("textbox", { name: "New thread comment" })).not.toBeInTheDocument()

    fireEvent.click(await screen.findByRole("button", { name: "Comment on selection" }))

    const toggle = await screen.findByRole("button", { name: "2 comments" })
    expect(toggle).toHaveAttribute("aria-expanded", "true")
    const composer = await screen.findByRole("textbox", { name: "New thread comment" })
    await waitFor(() => expect(composer).toHaveFocus())

    fireEvent.change(composer, { target: { value: "Drawer comment" } })
    fireEvent.click(screen.getByRole("button", { name: "Comment" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/comments", expect.objectContaining({ method: "POST" })))
    const commentRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1/comments")
    expect(JSON.parse(String(commentRequest?.[1]?.body))).toMatchObject({
      comment: {
        body: "Drawer comment",
        end_offset: 5,
        selected_markdown: "Alpha",
        selected_text: "Alpha",
        start_offset: 0
      }
    })
  })

  it("fully hides the comment drawer, including the collapsed count bar, when its close button is clicked", async () => {
    mockMobileViewport()
    mockFetch()
    renderSurface("/design_docs/1")

    const toggle = await screen.findByRole("button", { name: "2 comments" })
    fireEvent.click(toggle)
    expect(await screen.findByText("Needs evidence")).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Close comments" }))

    expect(screen.queryByRole("button", { name: "2 comments" })).not.toBeInTheDocument()
    expect(screen.queryByText("Needs evidence")).not.toBeInTheDocument()
    expect(screen.queryByTestId("design-doc-comment-drawer")).not.toBeInTheDocument()
  })

  it("reopens a fully dismissed comment drawer when a highlighted anchor is clicked", async () => {
    mockMobileViewport()
    mockFetch()
    const scrollIntoViewSpy = vi.fn()
    HTMLElement.prototype.scrollIntoView = scrollIntoViewSpy as typeof HTMLElement.prototype.scrollIntoView

    try {
      renderSurface("/design_docs/1")

      await screen.findByRole("button", { name: "2 comments" })
      fireEvent.click(screen.getByRole("button", { name: "Close comments" }))
      expect(screen.queryByTestId("design-doc-comment-drawer")).not.toBeInTheDocument()

      const body = await screen.findByRole("region", { name: "Design doc content" })
      fireEvent.click(within(body).getByText("beta"))

      const reopenedToggle = await screen.findByRole("button", { name: "2 comments" })
      expect(reopenedToggle).toHaveAttribute("aria-expanded", "true")
      expect(await screen.findByText("Needs evidence")).toBeInTheDocument()
    } finally {
      Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView")
    }
  })

  it("reopens a fully dismissed comment drawer when re-clicking the same already-focused highlighted anchor", async () => {
    mockMobileViewport()
    mockFetch()
    const scrollIntoViewSpy = vi.fn()
    HTMLElement.prototype.scrollIntoView = scrollIntoViewSpy as typeof HTMLElement.prototype.scrollIntoView

    try {
      renderSurface("/design_docs/1")

      const body = await screen.findByRole("region", { name: "Design doc content" })
      // Re-queried before each click below: focusing/unfocusing the anchor
      // re-renders DesignDocReadOnlyBody's dangerouslySetInnerHTML markup
      // (the focused mark's class changes), which replaces the DOM node
      // entirely -- a captured reference from before that render would be
      // stale/detached and clicking it would be a silent no-op.
      const findHighlight = () => within(body).getByText("beta")

      // Focus thread 7 first via its highlight, opening the drawer.
      fireEvent.click(findHighlight())
      const toggle = await screen.findByRole("button", { name: "2 comments" })
      expect(toggle).toHaveAttribute("aria-expanded", "true")

      // Dismiss, then click the *same* already-focused highlight again --
      // a naive implementation that only clears visibility (not focus)
      // leaves focusedThreadId unchanged, so this click is a no-op state
      // update that would never re-trigger the reopen effect.
      fireEvent.click(screen.getByRole("button", { name: "Close comments" }))
      expect(screen.queryByTestId("design-doc-comment-drawer")).not.toBeInTheDocument()

      fireEvent.click(findHighlight())

      const reopenedToggle = await screen.findByRole("button", { name: "2 comments" })
      expect(reopenedToggle).toHaveAttribute("aria-expanded", "true")
      expect(await screen.findByText("Needs evidence")).toBeInTheDocument()
    } finally {
      Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView")
    }
  })

  it("reopens a fully dismissed comment drawer and focuses the composer when commenting on a text selection", async () => {
    mockFetch()
    mockMobileViewport()
    renderSurface("/design_docs/1")

    await screen.findByRole("button", { name: "2 comments" })
    fireEvent.click(screen.getByRole("button", { name: "Close comments" }))
    expect(screen.queryByTestId("design-doc-comment-drawer")).not.toBeInTheDocument()

    const body = await screen.findByRole("region", { name: "Design doc content" })
    const textNode = within(body).getByText("Alpha").firstChild!
    const range = document.createRange()
    range.setStart(textNode, 0)
    range.setEnd(textNode, 5)
    window.getSelection()?.removeAllRanges()
    window.getSelection()?.addRange(range)

    fireEvent.mouseUp(body)
    fireEvent.click(screen.getByRole("button", { name: "Comment on selection" }))

    const toggle = await screen.findByRole("button", { name: "2 comments" })
    expect(toggle).toHaveAttribute("aria-expanded", "true")
    const composer = await screen.findByRole("textbox", { name: "New thread comment" })
    await waitFor(() => expect(composer).toHaveFocus())
  })

  it("docks the comment drawer with fixed positioning on the full mobile route so it stays visible while the document scrolls", async () => {
    mockMobileViewport()
    mockFetch()
    renderSurface("/design_docs/1")

    const drawer = await screen.findByTestId("design-doc-comment-drawer")
    expect(drawer.className).toContain("fixed")
    expect(drawer.className).not.toContain("sticky")
  })

  it("keeps sticky (not fixed) positioning for the comment drawer inside the compact chat panel", async () => {
    mockFetch()
    renderSurface("/chats/237")

    const drawer = await screen.findByTestId("design-doc-comment-drawer")
    expect(drawer.className).toContain("sticky")
    expect(drawer.className).not.toContain("fixed")
  })

  it("reserves bottom padding for the document body on the full mobile route while the drawer is visible, and releases it once dismissed", async () => {
    mockMobileViewport()
    mockFetch()
    const { container } = renderSurface("/design_docs/1")

    await screen.findByRole("region", { name: "Design doc content" })
    const documentSection = container.querySelector("section.min-w-0.space-y-4")
    expect(documentSection).not.toBeNull()
    expect(documentSection).toHaveClass("pb-14")

    fireEvent.click(screen.getByRole("button", { name: "Close comments" }))

    expect(documentSection).not.toHaveClass("pb-14")
  })

  it("keeps the desktop rail visible without a bottom-docked drawer or close button", async () => {
    mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByRole("toolbar", { name: "Formatting toolbar" })
    expect(screen.getByTestId("design-doc-rail-clip")).toBeInTheDocument()
    expect(screen.queryByTestId("design-doc-comment-drawer")).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Close comments" })).not.toBeInTheDocument()
  })

  it("keeps the design doc detail route editable by default on a desktop-width viewport", async () => {
    mockFetch()
    renderSurface("/design_docs/1")

    expect(await screen.findByRole("toolbar", { name: "Formatting toolbar" })).toBeInTheDocument()
    expect(screen.queryByRole("region", { name: "Design doc content" })).not.toBeInTheDocument()
    expect(screen.queryByTestId("design-doc-read-only-body")).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: "Edit" })).not.toBeInTheDocument()
  })

  it("loads the focused detail route without fetching or rendering list-page controls", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    expect(await screen.findByRole("textbox", { name: "Rich Text editor" })).toHaveTextContent("Alpha beta gamma")
    expect(screen.queryByRole("heading", { name: "Design Docs" })).not.toBeInTheDocument()
    expect(screen.queryByTestId("design-docs-filter-bar")).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: /DOC-1 Checkout design/ })).not.toBeInTheDocument()
    expect(screen.queryByRole("link", { name: /DOC-2 Billing design/ })).not.toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Design Docs smart folders" })).not.toBeInTheDocument()
    expect(fetchSpy.mock.calls.some(([input]) => String(input) === "/api/v1/app/design_docs")).toBe(false)
  })

  it("shows smart folders and filters in a mobile disclosure", async () => {
    mockMobileViewport()
    mockFetch()
    renderSurface()

    const mobileList = await screen.findByTestId("design-docs-mobile-list")
    expect(within(mobileList).getByText("Checkout design")).toBeInTheDocument()
    expect(within(mobileList).getByText("DOC-1")).toBeInTheDocument()
    expect(within(mobileList).getAllByText("draft")[0]).toBeInTheDocument()
    expect(within(mobileList).getByText("acme/widgets")).toBeInTheDocument()
    expect(within(mobileList).getAllByText("Owner")[0]).toBeInTheDocument()
    expect(within(mobileList).queryByText("Editor")).not.toBeInTheDocument()
    expect(within(mobileList).queryByText("v1")).not.toBeInTheDocument()
    expect(screen.queryByTestId("design-docs-table")).not.toBeInTheDocument()

    const disclosure = screen.getByText((_, element) => element?.textContent?.includes("All design docs") ?? false, { selector: "summary" })
    fireEvent.click(disclosure)

    expect(screen.getByTestId("design-docs-filter-bar")).toBeInTheDocument()
    expect(screen.getByRole("navigation", { name: "Design Docs smart folders" })).toBeInTheDocument()
    expect(await screen.findByRole("link", { name: "My docs 1" })).toBeInTheDocument()
    expect(screen.getByRole("link", { name: "Accepted docs 1" })).toBeInTheDocument()
  })

  const optionalColumns = indexPayload().controls.columns.optional.map((column) => column.key)

  it("persists visible Design Docs columns from the table menu", async () => {
    const fetchSpy = mockFetch()
    renderSurface()

    fireEvent.click(await screen.findByRole("button", { name: "Columns" }))
    fireEvent.click(screen.getByLabelText("Collaborators"))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/preferences", expect.objectContaining({ method: "PATCH" })))
    const request = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/preferences")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({
      preferences: {
        visible_columns: optionalColumns.filter((key) => key !== "collaborators")
      }
    })
  })

  it("persists reordered Design Docs columns from the Up/Down controls", async () => {
    const fetchSpy = mockFetch()
    renderSurface()

    fireEvent.click(await screen.findByRole("button", { name: "Columns" }))
    fireEvent.click(screen.getByLabelText("Move Repository up"))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/preferences", expect.objectContaining({ method: "PATCH" })))
    const request = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/preferences")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({
      preferences: {
        visible_columns: ["repository", "state", ...optionalColumns.slice(2)]
      }
    })
  })

  it("persists reordered Design Docs columns from global table header drag", async () => {
    const fetchSpy = mockFetch()
    renderSurface()

    const stateHeader = await screen.findByRole("columnheader", { name: /State/ })
    const ownerHeader = screen.getByRole("columnheader", { name: "Owner" })
    const transfer = dataTransfer()

    fireEvent.dragStart(stateHeader, { dataTransfer: transfer })
    fireEvent.dragOver(ownerHeader, { dataTransfer: transfer })
    fireEvent.drop(ownerHeader, { dataTransfer: transfer })

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/preferences", expect.objectContaining({ method: "PATCH" })))
    const request = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/preferences")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({
      preferences: {
        visible_columns: ["repository", "owner", "state", ...optionalColumns.slice(3)]
      }
    })
  })

  it("keeps dashboard-style sort indicators and navigates with sort params", async () => {
    mockFetch()
    renderSurface()

    const updatedHeader = await screen.findByRole("columnheader", { name: /Updated/ })
    expect(updatedHeader).toHaveAttribute("aria-sort", "descending")

    fireEvent.click(screen.getByRole("button", { name: /Title/ }))

    expect(await screen.findByTestId("location")).toHaveTextContent("/design_docs?sort=title&direction=asc")
  })

  it("persists reordered Design Docs columns from repository table header drag", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/repositories/10/design_docs")

    const repositoryHeader = await screen.findByRole("columnheader", { name: "Repository" })
    const ownerHeader = screen.getByRole("columnheader", { name: "Owner" })
    const transfer = dataTransfer()
    expect(repositoryHeader).toHaveClass("hidden")
    expect(repositoryHeader).toHaveClass("2xl:table-cell")

    fireEvent.dragStart(repositoryHeader, { dataTransfer: transfer })
    fireEvent.dragOver(ownerHeader, { dataTransfer: transfer })
    fireEvent.drop(ownerHeader, { dataTransfer: transfer })

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/preferences", expect.objectContaining({ method: "PATCH" })))
    const request = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/preferences")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({
      preferences: {
        visible_columns: ["state", "owner", "repository", ...optionalColumns.slice(3)]
      }
    })
  })

  it("keeps repository-scoped smart folders visible on desktop because the app sidebar does not own them", async () => {
    mockFetch()
    renderSurface("/repositories/10/design_docs")

    await screen.findByRole("link", { name: "My docs 1" })
    const folderNav = screen.getByRole("navigation", { name: "Design Docs smart folders" })
    const savedFolderNav = screen.getByRole("navigation", { name: "Design Docs smart folders saved" })

    expect(within(folderNav).getByRole("link", { name: "All design docs" })).toHaveAttribute("href", "/repositories/10/design_docs")
    expect(within(folderNav).getByRole("link", { name: "My docs 1" })).toBeInTheDocument()
    expect(within(savedFolderNav).getByRole("link", { name: "Accepted docs 1" })).toBeInTheDocument()
    expect(screen.getByTestId("design-docs-filter-bar")).toBeInTheDocument()
  })

  it("always shows the repository tab bar on the repo-scoped design docs page", async () => {
    mockFetch()
    renderSurface("/repositories/10/design_docs")

    await screen.findByRole("link", { name: "Design Docs" })
    const tabs = screen.getByRole("navigation", { name: "Repository tabs" })
    expect(within(tabs).getByRole("link", { name: "Overview" })).toBeInTheDocument()
    expect(screen.getByRole("heading", { name: "acme/widgets" })).toBeInTheDocument()
  })

  it("uses the explicit chat design doc instead of treating the chat route id as a doc id", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/chats/237")

    expect(await screen.findByRole("region", { name: "Design doc content" })).toHaveTextContent("Alpha beta gamma")
    expect(screen.queryByRole("heading", { name: "Design Docs" })).not.toBeInTheDocument()
    expect(screen.getAllByText("DOC-1").length).toBeGreaterThan(0)
    expect(screen.queryByTestId("design-docs-filter-bar")).not.toBeInTheDocument()
    expect(screen.queryByRole("navigation", { name: "Design Docs smart folders" })).not.toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1", expect.objectContaining({ credentials: "same-origin" }))
    expect(fetchSpy.mock.calls.some(([input]) => String(input) === "/api/v1/app/design_docs/237")).toBe(false)
    expect(fetchSpy.mock.calls.some(([input]) => String(input) === "/api/v1/app/design_docs")).toBe(false)
  })

  it("shows a chat empty state instead of guessing a design doc from the chat id", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/chats/237/empty")

    expect(await screen.findByText("No design docs are attached to this chat.")).toBeInTheDocument()
    expect(fetchSpy.mock.calls.some(([input]) => String(input).includes("/api/v1/app/design_docs/237"))).toBe(false)
    expect(fetchSpy.mock.calls.some(([input]) => String(input) === "/api/v1/app/design_docs")).toBe(false)
  })

  it("loads detail data when direct navigation uses a canonical DOC ref", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/DOC-1")

    expect(await screen.findByDisplayValue("Checkout design")).toBeInTheDocument()
    expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/DOC-1", expect.objectContaining({ credentials: "same-origin" }))
  })

  it("opens the Threads composer from a compact Markdown selection affordance", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const editor = screen.getByRole("textbox", { name: "Markdown editor" }) as HTMLTextAreaElement

    editor.setSelectionRange(6, 10)
    fireEvent.mouseUp(editor)
    expect(screen.getByRole("button", { name: "Comment on selection" })).toBeInTheDocument()
    expect(screen.queryByRole("textbox", { name: "Inline comment" })).not.toBeInTheDocument()
    expect(screen.queryByRole("textbox", { name: "Suggested replacement" })).not.toBeInTheDocument()
    expect(screen.getByRole("textbox", { name: "New thread comment" })).toBeInTheDocument()

    fireEvent.click(screen.getByRole("button", { name: "Comment on selection" }))
    await waitFor(() => expect(screen.getByRole("textbox", { name: "New thread comment" })).toHaveFocus())
    fireEvent.change(screen.getByRole("textbox", { name: "New thread comment" }), { target: { value: "Clarify this" } })
    fireEvent.click(screen.getByRole("button", { name: "Comment" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/comments", expect.objectContaining({ method: "POST" })))
    const commentRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1/comments")
    expect(JSON.parse(String(commentRequest?.[1]?.body))).toMatchObject({
      comment: { body: "Clarify this", start_offset: 6, end_offset: 10, selected_markdown: "beta" }
    })
    fireEvent.click(screen.getByRole("button", { name: "Resolve" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/threads/7/resolve", expect.objectContaining({ method: "POST" })))
  })

  it("keeps the compact selection affordance near right-side Markdown selections", async () => {
    mockFetch()
    renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const editor = screen.getByRole("textbox", { name: "Markdown editor" }) as HTMLTextAreaElement
    editor.getBoundingClientRect = vi.fn(() => ({
      bottom: 600,
      height: 600,
      left: 0,
      right: 900,
      top: 0,
      width: 900,
      x: 0,
      y: 0,
      toJSON: () => ({})
    }))

    fireEvent.change(editor, { target: { value: "Alpha beta gamma ".repeat(8) } })
    editor.setSelectionRange(80, 84)
    fireEvent.mouseUp(editor)

    const affordance = screen.getByRole("button", { name: "Comment on selection" }).parentElement
    expect(affordance).toHaveStyle({ left: "688px" })
  })

  it("opens the Threads composer from a compact Rich Text selection affordance", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const markdownEditor = screen.getByRole("textbox", { name: "Markdown editor" })
    fireEvent.change(markdownEditor, { target: { value: "Alpha **beta** gamma" } })
    fireEvent.click(await screen.findByRole("tab", { name: "Rich Text" }))
    const editor = screen.getByRole("textbox", { name: "Rich Text editor" })
    const textNode = within(editor).getByText("beta").firstChild!
    const range = document.createRange()
    range.setStart(textNode, 0)
    range.setEnd(textNode, 4)
    Object.defineProperty(range, "getBoundingClientRect", {
      configurable: true,
      value: vi.fn(() => ({
        bottom: 244,
        height: 24,
        left: 120,
        right: 160,
        top: 220,
        width: 40,
        x: 120,
        y: 220,
        toJSON: () => ({})
      }))
    })
    const geometrySpy = vi.spyOn(editor.parentElement!, "getBoundingClientRect").mockReturnValue({
      bottom: 700,
      height: 600,
      left: 20,
      right: 920,
      top: 100,
      width: 900,
      x: 20,
      y: 100,
      toJSON: () => ({})
    } as DOMRect)
    window.getSelection()?.removeAllRanges()
    window.getSelection()?.addRange(range)

    try {
      fireEvent.mouseUp(editor)
      const affordance = screen.getByRole("button", { name: "Comment on selection" }).parentElement
      expect(affordance).toHaveStyle({ top: "76px" })
      expect(screen.queryByRole("textbox", { name: "Inline comment" })).not.toBeInTheDocument()
      expect(screen.queryByRole("textbox", { name: "Suggested replacement" })).not.toBeInTheDocument()
      fireEvent.click(screen.getByRole("button", { name: "Comment on selection" }))
      await waitFor(() => expect(screen.getByRole("textbox", { name: "New thread comment" })).toHaveFocus())
      fireEvent.change(screen.getByRole("textbox", { name: "New thread comment" }), { target: { value: "Clarify intro" } })
      fireEvent.click(screen.getByRole("button", { name: "Comment" }))

      await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/comments", expect.objectContaining({ method: "POST" })))
      const commentRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1/comments")
      expect(JSON.parse(String(commentRequest?.[1]?.body))).toMatchObject({
        comment: { body: "Clarify intro", start_offset: 8, end_offset: 12, selected_markdown: "beta", selected_text: "beta" }
      })
    } finally {
      geometrySpy.mockRestore()
    }
  })

  it("keeps the compact Rich Text selection affordance beside near-top selections", async () => {
    mockFetch()
    renderSurface("/design_docs/1")

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const markdownEditor = screen.getByRole("textbox", { name: "Markdown editor" })
    fireEvent.change(markdownEditor, { target: { value: "Alpha **design** gamma" } })
    fireEvent.click(await screen.findByRole("tab", { name: "Rich Text" }))
    const editor = screen.getByRole("textbox", { name: "Rich Text editor" })
    const textNode = within(editor).getByText("design").firstChild!
    const range = document.createRange()
    range.setStart(textNode, 0)
    range.setEnd(textNode, 6)
    Object.defineProperty(range, "getBoundingClientRect", {
      configurable: true,
      value: vi.fn(() => ({
        bottom: 144,
        height: 24,
        left: 120,
        right: 168,
        top: 120,
        width: 48,
        x: 120,
        y: 120,
        toJSON: () => ({})
      }))
    })
    const geometrySpy = vi.spyOn(editor.parentElement!, "getBoundingClientRect").mockReturnValue({
      bottom: 700,
      height: 600,
      left: 20,
      right: 920,
      top: 100,
      width: 900,
      x: 20,
      y: 100,
      toJSON: () => ({})
    } as DOMRect)
    window.getSelection()?.removeAllRanges()
    window.getSelection()?.addRange(range)

    try {
      fireEvent.mouseUp(editor)
      const affordance = screen.getByRole("button", { name: "Comment on selection" }).parentElement
      expect(affordance).toHaveStyle({ left: "156px", top: "8px" })
    } finally {
      geometrySpy.mockRestore()
    }
  })

  it("submits a selected-text comment with Cmd+Enter", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const editor = screen.getByRole("textbox", { name: "Markdown editor" }) as HTMLTextAreaElement

    editor.setSelectionRange(6, 10)
    fireEvent.mouseUp(editor)
    fireEvent.click(screen.getByRole("button", { name: "Comment on selection" }))
    await waitFor(() => expect(screen.getByRole("textbox", { name: "New thread comment" })).toHaveFocus())

    const composer = screen.getByRole("textbox", { name: "New thread comment" })
    fireEvent.change(composer, { target: { value: "Shortcut comment" } })
    fireEvent.keyDown(composer, { key: "Enter", metaKey: true })

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/comments", expect.objectContaining({ method: "POST" })))
    const commentRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1/comments")
    expect(JSON.parse(String(commentRequest?.[1]?.body))).toMatchObject({
      comment: { body: "Shortcut comment", start_offset: 6, end_offset: 10, selected_markdown: "beta" }
    })
  })

  it("dismisses the Rich Text selection comment affordance when selection is cleared", async () => {
    mockFetch()
    renderSurface("/design_docs/1")

    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const textNode = within(editor).getByText("Alpha").firstChild!
    const range = document.createRange()
    range.setStart(textNode, 0)
    range.setEnd(textNode, 5)
    window.getSelection()?.removeAllRanges()
    window.getSelection()?.addRange(range)

    fireEvent.mouseUp(editor)
    expect(screen.getByRole("button", { name: "Comment on selection" })).toBeInTheDocument()
    expect(screen.getByRole("textbox", { name: "New thread comment" })).toBeInTheDocument()

    window.getSelection()?.removeAllRanges()
    fireEvent.blur(editor)

    await waitFor(() => expect(screen.queryByRole("button", { name: "Comment on selection" })).not.toBeInTheDocument())
    expect(screen.queryByRole("textbox", { name: "New thread comment" })).not.toBeInTheDocument()
  })

  it("creates Rich Text comments from source offsets in long formatted list docs", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")
    const markdown = [
      "# Backlog",
      "",
      "- First item with `code` and [link](https://example.test).",
      "- Second item after enough syntax to drift rendered offsets.",
      "",
      "## Open Questions",
      "",
      "- Should backlogged Jobs be owned, claimed, both, or neither by default?"
    ].join("\n")

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const markdownEditor = screen.getByRole("textbox", { name: "Markdown editor" })
    fireEvent.change(markdownEditor, { target: { value: markdown } })
    fireEvent.click(await screen.findByRole("tab", { name: "Rich Text" }))
    const editor = screen.getByRole("textbox", { name: "Rich Text editor" })
    const selected = "Should backlogged Jobs be owned, claimed, both, or neither by default?"
    const textNode = within(editor).getByText(selected).firstChild!
    const range = document.createRange()
    range.setStart(textNode, 0)
    range.setEnd(textNode, selected.length)
    window.getSelection()?.removeAllRanges()
    window.getSelection()?.addRange(range)

    fireEvent.mouseUp(editor)
    fireEvent.click(screen.getByRole("button", { name: "Comment on selection" }))
    await waitFor(() => expect(screen.getByRole("textbox", { name: "New thread comment" })).toHaveFocus())
    fireEvent.change(screen.getByRole("textbox", { name: "New thread comment" }), { target: { value: "Clarify question" } })
    fireEvent.click(screen.getByRole("button", { name: "Comment" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/comments", expect.objectContaining({ method: "POST" })))
    const commentRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1/comments")
    expect(JSON.parse(String(commentRequest?.[1]?.body))).toMatchObject({
      comment: {
        body: "Clarify question",
        start_offset: markdown.indexOf(selected),
        end_offset: markdown.indexOf(selected) + selected.length,
        selected_markdown: selected,
        selected_text: selected
      }
    })
  })

  it("keeps Rich Text comment offsets correct for a selection made right after an in-place edit", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")
    const markdown = "Intro line.\n\nTarget phrase to comment on."
    const selected = "Target phrase to comment on."
    const inserted = "REVISED "

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const markdownEditor = screen.getByRole("textbox", { name: "Markdown editor" })
    fireEvent.change(markdownEditor, { target: { value: markdown } })
    fireEvent.click(await screen.findByRole("tab", { name: "Rich Text" }))
    const editor = screen.getByRole("textbox", { name: "Rich Text editor" })

    // Simulate typing while the editor keeps focus: the full re-render effect
    // intentionally skips the live DOM while focused (so it doesn't clobber the
    // cursor), so this must exercise the incremental data-source-* patch on its
    // own, without a masking full re-render.
    editor.focus()
    const introTextNode = within(editor).getByText("Intro line.").firstChild as Text
    introTextNode.data = inserted + introTextNode.data
    fireEvent.input(editor)

    const targetTextNode = within(editor).getByText(selected).firstChild!
    const range = document.createRange()
    range.setStart(targetTextNode, 0)
    range.setEnd(targetTextNode, selected.length)
    window.getSelection()?.removeAllRanges()
    window.getSelection()?.addRange(range)

    fireEvent.mouseUp(editor)
    fireEvent.click(screen.getByRole("button", { name: "Comment on selection" }))
    await waitFor(() => expect(screen.getByRole("textbox", { name: "New thread comment" })).toHaveFocus())
    fireEvent.change(screen.getByRole("textbox", { name: "New thread comment" }), { target: { value: "Still correct" } })
    fireEvent.click(screen.getByRole("button", { name: "Comment" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/comments", expect.objectContaining({ method: "POST" })))
    const commentRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1/comments")
    const expectedOffset = markdown.indexOf(selected) + inserted.length
    expect(JSON.parse(String(commentRequest?.[1]?.body))).toMatchObject({
      comment: {
        body: "Still correct",
        start_offset: expectedOffset,
        end_offset: expectedOffset + selected.length,
        selected_markdown: selected,
        selected_text: selected
      }
    })
  })

  it("synchronizes focus between inline highlights and the comment rail", async () => {
    mockFetch()
    const { container } = renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const editor = screen.getByRole("textbox", { name: "Markdown editor" }) as HTMLTextAreaElement

    expect(container.querySelector("mark[data-anchor-status='active']")).not.toBeNull()
    fireEvent.click(screen.getByText("Needs evidence"))

    expect(editor.selectionStart).toBe(6)
    expect(editor.selectionEnd).toBe(10)

    fireEvent.click(screen.getByRole("tab", { name: "Rich Text" }))
    const richEditor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    fireEvent.click(await within(richEditor).findByText("beta"))

    expect(screen.getByText("Needs evidence").closest("[data-anchor-offset]")).toHaveClass("border-amber-400")
  })

  it("synchronizes focus between an inline suggestion mark and its rail card", async () => {
    mockFetch()
    renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const editor = screen.getByRole("textbox", { name: "Markdown editor" }) as HTMLTextAreaElement

    fireEvent.click(screen.getByText("Use newer name"))
    expect(editor.selectionStart).toBe(11)
    expect(editor.selectionEnd).toBe(16)

    fireEvent.click(screen.getByRole("tab", { name: "Rich Text" }))
    const richEditor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    fireEvent.click(await within(richEditor).findByText("gamma"))

    expect(screen.getByText("Use newer name").closest("[data-anchor-offset]")).toHaveClass("border-amber-400")
  })

  it("keeps the Threads rail in document order -- not grouped by comment vs. suggestion -- when anchors interleave", async () => {
    const markdown = "Alpha Bravo Charlie Delta"
    const interleavedDoc = {
      ...docDetail,
      markdown,
      rendered_markdown: markdown,
      open_threads_count: 1,
      pending_suggestions_count: 1,
      threads: [
        {
          ...docDetail.threads[0],
          id: 201,
          anchor: {
            ...docDetail.threads[0].anchor,
            id: 301,
            marker_id: "t1",
            start_offset: 12,
            end_offset: 19,
            last_known_start_offset: 12,
            last_known_end_offset: 19,
            selected_markdown: "Charlie",
            selected_text: "Charlie"
          },
          agent_run: null,
          comments: [
            {
              id: 401,
              author_kind: "user",
              author: docDetail.owner,
              design_doc_agent_run_id: null,
              body: "Later thread comment",
              created_at: "2026-08-29T12:01:00Z",
              updated_at: "2026-08-29T12:01:00Z"
            }
          ]
        }
      ],
      suggestions: [
        {
          ...docDetail.suggestions[0],
          id: 90,
          original_markdown: "Alpha",
          suggested_markdown: "AlphaX",
          proposed_markdown: "AlphaX",
          change_summary: "Earlier suggestion summary",
          anchor: {
            ...docDetail.suggestions[0].anchor,
            id: 302,
            marker_id: "s1",
            start_offset: 0,
            end_offset: 5,
            last_known_start_offset: 0,
            last_known_end_offset: 5,
            selected_markdown: "Alpha",
            selected_text: "Alpha"
          },
          thread: null
        }
      ]
    }
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1") {
        return jsonResponse({ design_doc: interleavedDoc })
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    renderSurface("/design_docs/1")
    const suggestion = await screen.findByText("Earlier suggestion summary")
    const comment = await screen.findByText("Later thread comment")
    expect(suggestion.compareDocumentPosition(comment) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy()
  })

  it("does not give the Threads rail its own scrolling container", async () => {
    mockFetch()
    renderSurface("/design_docs/1")

    const rail = await screen.findByRole("complementary")
    expect(within(rail).getByRole("heading", { name: "Threads" })).toBeInTheDocument()
    expect(rail.querySelector('[class*="overflow-y"]')).toBeNull()
  })

  it("reserves layout height for a rail stack shifted down to an anchor", async () => {
    mockFetch()
    const { container } = renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    await screen.findByText("Needs evidence")

    vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockImplementation(function (this: HTMLElement) {
      const base = { width: 300, left: 0, right: 300, x: 0, y: 0, toJSON: () => ({}) }
      if (this.dataset.testid === "design-doc-rail-stack") return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
      if (this.dataset.threadId === "7") return { ...base, top: 120, bottom: 120, height: 0 } as DOMRect
      if (this.hasAttribute("data-anchor-offset")) return { ...base, top: 0, bottom: 40, height: 40 } as DOMRect
      return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
    })

    fireEvent(window, new Event("resize"))

    await waitFor(() => {
      expect(container.querySelector('[data-testid="design-doc-rail-stack"]')).toHaveStyle({ transform: "translateY(120px)" })
      expect(container.querySelector('[data-testid="design-doc-rail-clip"]')).toHaveStyle({ paddingBottom: "120px" })
    })
  })

  it("measures the rail's anchor offset against the stable clip wrapper, not the transformed stack it writes translateY to", async () => {
    // Regression test: recomputeNow used to read its own containerTop from
    // railStackRef -- the same element it writes `transform: translateY(...)`
    // onto -- so a rapid scroll could read a mid-transition rect and jitter
    // the card between its anchor and the viewport top. Here the (buggy)
    // stack element's rect is deliberately different from the stable clip
    // wrapper's rect; the resulting stackShift must follow the clip wrapper.
    mockFetch()
    const { container } = renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    await screen.findByText("Needs evidence")

    vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockImplementation(function (this: HTMLElement) {
      const base = { width: 300, left: 0, right: 300, x: 0, y: 0, toJSON: () => ({}) }
      // A stale/mid-transition read of the transformed stack node -- must be ignored.
      if (this.dataset.testid === "design-doc-rail-stack") return { ...base, top: -500, bottom: -500, height: 0 } as DOMRect
      if (this.dataset.testid === "design-doc-rail-clip") return { ...base, top: 40, bottom: 40, height: 0 } as DOMRect
      if (this.dataset.threadId === "7") return { ...base, top: 160, bottom: 160, height: 0 } as DOMRect
      if (this.hasAttribute("data-anchor-offset")) return { ...base, top: 0, bottom: 40, height: 40 } as DOMRect
      return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
    })

    fireEvent(window, new Event("resize"))

    await waitFor(() => {
      // 160 (marker top) - 40 (clip wrapper top) = 120, never the -500-derived value.
      expect(container.querySelector('[data-testid="design-doc-rail-stack"]')).toHaveStyle({ transform: "translateY(120px)" })
    })
  })

  it("pushes cards above the top edge, without overlap or reordering, to keep a clicked anchor aligned with its card", async () => {
    const markdown = "Alpha Bravo Charlie"
    const clusterDoc = {
      ...docDetail,
      markdown,
      rendered_markdown: markdown,
      suggestions: [],
      open_threads_count: 3,
      pending_suggestions_count: 0,
      threads: [0, 6, 12].map((startOffset, index) => ({
        ...docDetail.threads[0],
        id: 101 + index,
        agent_run: null,
        anchor: {
          ...docDetail.threads[0].anchor,
          id: 201 + index,
          marker_id: `c${index}`,
          start_offset: startOffset,
          end_offset: startOffset + 5,
          last_known_start_offset: startOffset,
          last_known_end_offset: startOffset + 5
        },
        comments: [
          {
            id: 301 + index,
            author_kind: "user",
            author: docDetail.owner,
            design_doc_agent_run_id: null,
            body: ["First note", "Second note", "Third note"][index],
            created_at: "2026-08-29T12:01:00Z",
            updated_at: "2026-08-29T12:01:00Z"
          }
        ]
      }))
    }
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1") {
        return jsonResponse({ design_doc: clusterDoc })
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    const { container } = renderSurface("/design_docs/1")
    await screen.findByText("First note")

    const markerTops: Record<string, number> = { "101": 0, "102": 10, "103": 20 }
    vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockImplementation(function (this: HTMLElement) {
      const base = { width: 300, left: 0, right: 300, x: 0, y: 0, toJSON: () => ({}) }
      if (this.dataset.testid === "design-doc-rail-stack") return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
      const threadId = this.dataset.threadId
      if (threadId && markerTops[threadId] != null) {
        const top = markerTops[threadId]
        return { ...base, top, bottom: top, height: 0 } as DOMRect
      }
      if (this.hasAttribute("data-anchor-offset")) return { ...base, top: 0, bottom: 40, height: 40 } as DOMRect
      return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
    })

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    fireEvent.click(screen.getByText("Third note"))

    await waitFor(() => {
      expect(container.querySelector('[data-testid="design-doc-rail-stack"]')).toHaveStyle({ transform: "translateY(-84px)" })
    })
    expect(container.querySelector('[data-testid="design-doc-rail-clip"]')).toHaveClass("overflow-hidden")
    // Pinned to its own anchor (the clicked pivot).
    expect(screen.getByText("Third note").closest("[data-anchor-offset]")).toHaveStyle({ marginTop: "12px" })
    // Pushed up to make room, in the same 12px minimum gap -- never overlapping,
    // never reordered even though it's now visually above its own anchor.
    expect(screen.getByText("Second note").closest("[data-anchor-offset]")).toHaveStyle({ marginTop: "12px" })
    // The whole stack's shift (-84px) carries the first card up front -- it
    // keeps a 0px margin of its own, same as any unshifted first card.
    expect(screen.getByText("First note").closest("[data-anchor-offset]")).toHaveStyle({ marginTop: "0px" })
  })

  it("only scrolls the in-document anchor into view on focus, never a second competing scroll on the rail card", async () => {
    // Regression test: focusing a thread used to scroll both the anchor mark
    // (`block: "center"`) and the rail card (`block: "nearest"`) into view.
    // Once a focused card becomes the rail-layout pivot, its position is
    // defined to already match the anchor -- a second scroll computed
    // against the card's pre-recompute position raced the layout effect's
    // own DOM changes, most visibly for the last rail entry (becoming the
    // pivot can shrink the whole stack once it stops absorbing collision
    // push-down from earlier entries), leaving the page scrolled to a
    // stale, sometimes out-of-range position. Only the anchor should ever
    // be an explicit scroll target; the card catches up via layout alone.
    const words = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot", "Golf"]
    const markdown = words.join(" ")
    const multiThreadDoc = {
      ...docDetail,
      markdown,
      rendered_markdown: markdown,
      suggestions: [],
      open_threads_count: words.length,
      pending_suggestions_count: 0,
      threads: words.map((word, index) => {
        const start = markdown.indexOf(word)
        return {
          ...docDetail.threads[0],
          id: 500 + index,
          agent_run: null,
          anchor: {
            ...docDetail.threads[0].anchor,
            id: 600 + index,
            marker_id: `w${index}`,
            start_offset: start,
            end_offset: start + word.length,
            last_known_start_offset: start,
            last_known_end_offset: start + word.length
          },
          comments: [
            {
              id: 700 + index,
              author_kind: "user",
              author: docDetail.owner,
              design_doc_agent_run_id: null,
              body: `${word} note`,
              created_at: "2026-08-29T12:01:00Z",
              updated_at: "2026-08-29T12:01:00Z"
            }
          ]
        }
      })
    }
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1") {
        return jsonResponse({ design_doc: multiThreadDoc })
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    const scrollIntoViewSpy = vi.fn()
    HTMLElement.prototype.scrollIntoView = scrollIntoViewSpy as typeof HTMLElement.prototype.scrollIntoView

    try {
      renderSurface("/design_docs/1")
      await screen.findByText("Golf note")

      fireEvent.click(screen.getByText("Golf note"))

      await waitFor(() => {
        expect(scrollIntoViewSpy).toHaveBeenCalledWith(expect.objectContaining({ block: "center" }))
      })
      expect(scrollIntoViewSpy).not.toHaveBeenCalledWith(expect.objectContaining({ block: "nearest" }))
    } finally {
      Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView")
    }
  })

  it("recomputes card alignment when the window resizes", async () => {
    mockFetch()
    const { container } = renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    await screen.findByText("Needs evidence")

    let markerTop = 100
    vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockImplementation(function (this: HTMLElement) {
      const base = { width: 300, left: 0, right: 300, x: 0, y: 0, toJSON: () => ({}) }
      if (this.dataset.testid === "design-doc-rail-stack") return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
      if (this.dataset.threadId === "7") return { ...base, top: markerTop, bottom: markerTop, height: 0 } as DOMRect
      if (this.hasAttribute("data-anchor-offset")) return { ...base, top: 0, bottom: 40, height: 40 } as DOMRect
      return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
    })

    fireEvent.click(screen.getByText("Needs evidence"))
    await waitFor(() => {
      expect(container.querySelector('[data-testid="design-doc-rail-stack"]')).toHaveStyle({ transform: "translateY(100px)" })
      expect(container.querySelector('[data-testid="design-doc-rail-clip"]')).toHaveStyle({ paddingBottom: "100px" })
    })

    markerTop = 250
    fireEvent(window, new Event("resize"))

    await waitFor(() => {
      expect(container.querySelector('[data-testid="design-doc-rail-stack"]')).toHaveStyle({ transform: "translateY(250px)" })
      expect(container.querySelector('[data-testid="design-doc-rail-clip"]')).toHaveStyle({ paddingBottom: "250px" })
    })
  })

  it("recomputes focused card alignment as scrolling changes anchor geometry", async () => {
    mockFetch()
    const { container } = renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    await screen.findByText("Needs evidence")

    let markerTop = 360
    vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockImplementation(function (this: HTMLElement) {
      const base = { width: 300, left: 0, right: 300, x: 0, y: 0, toJSON: () => ({}) }
      if (this.dataset.testid === "design-doc-rail-stack") return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
      if (this.dataset.threadId === "7") return { ...base, top: markerTop, bottom: markerTop, height: 0 } as DOMRect
      if (this.hasAttribute("data-anchor-offset")) return { ...base, top: 0, bottom: 40, height: 40 } as DOMRect
      return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
    })

    fireEvent.click(screen.getByText("Needs evidence"))
    await waitFor(() => {
      expect(container.querySelector('[data-testid="design-doc-rail-stack"]')).toHaveStyle({ transform: "translateY(360px)" })
    })

    markerTop = 96
    fireEvent.scroll(window)

    await waitFor(() => {
      expect(container.querySelector('[data-testid="design-doc-rail-stack"]')).toHaveStyle({ transform: "translateY(96px)" })
    })
  })

  it("scopes rail alignment offsets to the desktop side-by-side layout", async () => {
    mockFetch()
    const { container } = renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    await screen.findByText("Needs evidence")

    vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockImplementation(function (this: HTMLElement) {
      const base = { width: 300, left: 0, right: 300, x: 0, y: 0, toJSON: () => ({}) }
      if (this.dataset.testid === "design-doc-rail-stack") return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
      if (this.dataset.threadId === "7") return { ...base, top: 320, bottom: 320, height: 0 } as DOMRect
      if (this.hasAttribute("data-anchor-offset")) return { ...base, top: 0, bottom: 40, height: 40 } as DOMRect
      return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
    })

    fireEvent.click(screen.getByText("Needs evidence"))

    await waitFor(() => {
      expect(container.querySelector('[data-testid="design-doc-rail-stack"]')).toHaveStyle({ transform: "translateY(320px)" })
      expect(container.querySelector('[data-testid="design-doc-rail-clip"]')).toHaveStyle({ paddingBottom: "320px" })
    })
    expect(container.querySelector('[data-testid="design-doc-rail-stack"]')).toHaveClass("max-xl:!transform-none")
    expect(container.querySelector('[data-testid="design-doc-rail-clip"]')).toHaveClass("max-xl:!pb-0")
  })

  it("renders block-level suggestions as red/green anchored document diffs and structured thread diffs", async () => {
    const blockSuggestion = {
      ...docDetail.suggestions[0],
      id: 51,
      original_markdown: "# Old Title",
      suggested_markdown: "# New Title\n\n## Context\n\nAdded",
      proposed_markdown: "# New Title\n\n## Context\n\nAdded",
      render_mode: "block" as const,
      change_summary: "Replace title and add context",
      anchor: {
        ...docDetail.suggestions[0].anchor,
        start_offset: 0,
        end_offset: "# Old Title".length,
        last_known_start_offset: 0,
        last_known_end_offset: "# Old Title".length,
        selected_markdown: "# Old Title",
        selected_text: "# Old Title"
      },
      thread: {
        ...docDetail.suggestions[0].thread!,
        id: 51,
        comments: [],
        anchor: {
          ...docDetail.suggestions[0].thread!.anchor,
          start_offset: 0,
          end_offset: "# Old Title".length,
          last_known_start_offset: 0,
          last_known_end_offset: "# Old Title".length,
          selected_markdown: "# Old Title",
          selected_text: "# Old Title"
        }
      }
    }
    const blockDoc = {
      ...docDetail,
      markdown: "# Old Title\n\n## Problem\n\nBody",
      rendered_markdown: "# Old Title\n\n## Problem\n\nBody",
      threads: [blockSuggestion.thread],
      suggestions: [blockSuggestion]
    }
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1") {
        return jsonResponse({ design_doc: blockDoc })
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    const { container } = renderSurface("/design_docs/1")
    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })

    expect(editor).toHaveTextContent("Old Title")
    expect(within(editor).getByText("# Old Title").closest("del")).toHaveClass("text-warning", "decoration-warning")
    expect(
      within(editor)
        .getByText(/# New Title/)
        .closest("ins")
    ).toHaveClass("text-success", "no-underline")
    expect(container.querySelector("[data-block-suggestion-state='pending']")).not.toBeNull()
    expect(screen.getByText("Current")).toBeInTheDocument()
    expect(screen.getByText("Proposed")).toBeInTheDocument()
    expect(within(editor).getByText(/## Context/)).toBeInTheDocument()
    expect(within(screen.getByRole("complementary")).getByText(/## Context/)).toBeInTheDocument()
  })

  it("aligns an initially visible lower suggestion card to its source-offset fallback when the inline marker is unavailable", async () => {
    const markdown = ["Intro", "", "## Summary", "", "Body"].join("\n")
    const start = markdown.indexOf("Summary")
    const lowerSuggestionDoc = {
      ...docDetail,
      markdown,
      rendered_markdown: markdown,
      threads: [],
      suggestions: [
        {
          ...docDetail.suggestions[0],
          id: 61,
          original_markdown: "Summary",
          suggested_markdown: "Plan",
          proposed_markdown: "Plan",
          render_mode: "block" as const,
          change_summary: "Rename summary",
          anchor: {
            ...docDetail.suggestions[0].anchor,
            start_offset: start,
            end_offset: start + "Summary".length,
            last_known_start_offset: start,
            last_known_end_offset: start + "Summary".length,
            selected_markdown: "Summary",
            selected_text: "Summary"
          },
          thread: null
        }
      ]
    }
    vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1") {
        return jsonResponse({ design_doc: lowerSuggestionDoc })
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    const { container } = renderSurface("/design_docs/1")
    await screen.findByText("Rename summary")

    vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockImplementation(function (this: HTMLElement) {
      const base = { width: 300, left: 0, right: 300, x: 0, y: 0, toJSON: () => ({}) }
      if (this.dataset.testid === "design-doc-rail-stack") return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
      if (this.getAttribute("aria-label") === "Rich Text editor") return { ...base, top: 0, bottom: 576, height: 576 } as DOMRect
      if (this.hasAttribute("data-source-start")) return { ...base, top: 64, bottom: 88, height: 24 } as DOMRect
      if (this.hasAttribute("data-anchor-offset")) return { ...base, top: 0, bottom: 80, height: 80 } as DOMRect
      return { ...base, top: 0, bottom: 0, height: 0 } as DOMRect
    })
    container.querySelector("[data-suggestion-id='61']")?.removeAttribute("data-suggestion-id")

    fireEvent(window, new Event("resize"))

    await waitFor(() => {
      expect(container.querySelector('[data-testid="design-doc-rail-stack"]')).toHaveStyle({ transform: "translateY(64px)" })
    })
  })

  function enabledReplyButton() {
    const buttons = screen.getAllByRole("button", { name: "Reply" }).filter((button) => button.matches(":enabled"))
    expect(buttons).toHaveLength(1)
    return buttons[0]
  }

  it("groups replies beneath their parent comment thread", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByText("Needs evidence")
    expect(screen.getByText("Syrus is drafting...")).toBeInTheDocument()
    fireEvent.change(screen.getByRole("textbox", { name: "Reply to thread 7" }), { target: { value: "Follow up" } })
    fireEvent.click(enabledReplyButton())

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/comments", expect.objectContaining({ method: "POST" })))
    const replyRequest = fetchSpy.mock.calls.filter((call) => String(call[0]) === "/api/v1/app/design_docs/1/comments").at(-1)
    expect(JSON.parse(String(replyRequest?.[1]?.body))).toMatchObject({
      comment: { body: "Follow up", thread_id: 7 }
    })
    expect(await screen.findByText("Follow up")).toBeInTheDocument()
  })

  it("submits replies with Cmd+Enter", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByText("Needs evidence")
    const composer = screen.getByRole("textbox", { name: "Reply to thread 7" })
    fireEvent.change(composer, { target: { value: "Follow up" } })
    fireEvent.keyDown(composer, { key: "Enter", metaKey: true })

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/comments", expect.objectContaining({ method: "POST" })))
    const replyRequest = fetchSpy.mock.calls.filter((call) => String(call[0]) === "/api/v1/app/design_docs/1/comments").at(-1)
    expect(JSON.parse(String(replyRequest?.[1]?.body))).toMatchObject({
      comment: { body: "Follow up", thread_id: 7 }
    })
    expect(await screen.findByText("Follow up")).toBeInTheDocument()
  })

  it("disables reply submission while the request is pending", async () => {
    let finishReply: ((response: Response) => void) | undefined
    const replyResponse = new Promise<Response>((resolve) => {
      finishReply = resolve
    })
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1" && (!init || init.method === undefined)) {
        return jsonResponse({ design_doc: docDetail })
      }
      if (url.pathname === "/api/v1/app/design_docs/1/comments" && init?.method === "POST") return replyResponse

      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })
    renderSurface("/design_docs/1")

    await screen.findByText("Needs evidence")
    const composer = screen.getByRole("textbox", { name: "Reply to thread 7" })
    fireEvent.change(composer, { target: { value: "Follow up" } })
    const replyButton = enabledReplyButton()
    fireEvent.keyDown(composer, { key: "Enter", metaKey: true })

    await waitFor(() => expect(replyButton).toBeDisabled())
    fireEvent.click(replyButton)
    fireEvent.keyDown(composer, { key: "Enter", metaKey: true })
    expect(fetchSpy.mock.calls.filter((call) => String(call[0]) === "/api/v1/app/design_docs/1/comments")).toHaveLength(1)

    await act(async () => {
      finishReply?.(jsonResponse({ design_doc: docDetail, message: "Comment created." }, 201))
      await replyResponse
    })
    await waitFor(() => expect(composer).toHaveValue(""))
  })

  it("supports replies on pending suggestion threads", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByText("Use newer name")
    expect(screen.getByText("Why this wording?")).toBeInTheDocument()
    fireEvent.change(screen.getByRole("textbox", { name: "Reply to suggestion 9" }), { target: { value: "Agreed" } })
    fireEvent.click(screen.getAllByRole("button", { name: "Reply" }).at(-1)!)

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/comments", expect.objectContaining({ method: "POST" })))
    const replyRequest = fetchSpy.mock.calls.filter((call) => String(call[0]) === "/api/v1/app/design_docs/1/comments").at(-1)
    expect(JSON.parse(String(replyRequest?.[1]?.body))).toMatchObject({
      comment: { body: "Agreed", thread_id: 17 }
    })
    expect(await screen.findByText("Agreed")).toBeInTheDocument()
  })

  it("removes reviewed suggestions from active threads after accept or reject", async () => {
    const fetchSpy = mockFetch()
    const acceptedRender = renderSurface("/design_docs/1")

    await screen.findByText("Use newer name")
    fireEvent.click(screen.getByRole("button", { name: "Accept" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/suggestions/9/accept", expect.objectContaining({ method: "POST" })))
    await waitFor(() => expect(screen.queryByText("Use newer name")).not.toBeInTheDocument())
    expect(screen.queryByText("Why this wording?")).not.toBeInTheDocument()
    expect(screen.getByRole("textbox", { name: "Rich Text editor" })).toHaveTextContent("Alpha beta delta")

    acceptedRender.unmount()
    renderSurface("/design_docs/1")
    await screen.findByText("Use newer name")
    fireEvent.click(screen.getByRole("button", { name: "Reject" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/suggestions/9/reject", expect.objectContaining({ method: "POST" })))
    await waitFor(() => expect(screen.queryByText("Use newer name")).not.toBeInTheDocument())
    expect(screen.queryByText("Why this wording?")).not.toBeInTheDocument()
  })

  it("keeps the viewport anchored after reviewing a suggestion", async () => {
    const fetchSpy = mockFetch()
    const scrollIntoViewSpy = vi.fn()
    const scrollToSpy = vi.fn()
    const originalScrollIntoView = HTMLElement.prototype.scrollIntoView
    const originalScrollTo = window.scrollTo
    const originalScrollX = Object.getOwnPropertyDescriptor(window, "scrollX")
    const originalScrollY = Object.getOwnPropertyDescriptor(window, "scrollY")
    HTMLElement.prototype.scrollIntoView = scrollIntoViewSpy as typeof HTMLElement.prototype.scrollIntoView
    window.scrollTo = scrollToSpy as typeof window.scrollTo
    Object.defineProperty(window, "scrollX", { configurable: true, value: 12 })
    Object.defineProperty(window, "scrollY", { configurable: true, value: 480 })

    try {
      renderSurface("/design_docs/1")

      await screen.findByText("Use newer name")
      fireEvent.click(screen.getByRole("button", { name: "Accept" }))

      await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/suggestions/9/accept", expect.objectContaining({ method: "POST" })))
      await waitFor(() => expect(screen.queryByText("Use newer name")).not.toBeInTheDocument())
      await waitFor(() => expect(scrollToSpy).toHaveBeenCalledWith(12, 480))
      expect(scrollIntoViewSpy).not.toHaveBeenCalledWith(expect.objectContaining({ block: "start" }))
    } finally {
      HTMLElement.prototype.scrollIntoView = originalScrollIntoView
      window.scrollTo = originalScrollTo
      if (originalScrollX) Object.defineProperty(window, "scrollX", originalScrollX)
      else Reflect.deleteProperty(window, "scrollX")
      if (originalScrollY) Object.defineProperty(window, "scrollY", originalScrollY)
      else Reflect.deleteProperty(window, "scrollY")
    }
  })

  it("does not serialize pending Rich Text suggestion previews into canonical markdown before accepting one", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/4")

    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    expect(editor).toHaveTextContent("Nested .syrus.yml discovery should be automatic once a target graph exists.")
    Array.from(editor.querySelectorAll("[data-inline-suggestion-state]")).forEach((preview) => {
      preview.replaceWith(...Array.from(preview.childNodes))
    })
    fireEvent.input(editor)
    fireEvent.click(screen.getByRole("button", { name: "Save" }))
    fireEvent.click(screen.getByRole("button", { name: "Save" }))
    fireEvent.click(screen.getAllByRole("button", { name: "Accept" })[0])

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/4", expect.objectContaining({ method: "PATCH" })))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/4/suggestions/31/accept", expect.objectContaining({ method: "POST" })))
    const updateRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/4" && call[1]?.method === "PATCH")
    const markdown = JSON.parse(String(updateRequest?.[1]?.body)).design_doc.markdown

    expect(markdown).toBe(openQuestionsMarkdown)
    expect(markdown).not.toContain("automatic or opt-in?Nested")
    expect(markdown).not.toContain("first-class targets?Graders")
    expect(markdown).not.toContain("repository defaults?Project")
  })

  it("orders multiple Rich Text accepts after a pending autosave without serializing review decorations", async () => {
    let resolveAutosave: ((response: Response) => void) | undefined
    const calls: string[] = []
    let autosavedMarkdown = ""
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/4" && (!init || init.method === undefined)) {
        return jsonResponse({ design_doc: openQuestionsDocDetail })
      }
      if (url.pathname === "/api/v1/app/design_docs/4" && init?.method === "PATCH") {
        calls.push("autosave")
        autosavedMarkdown = JSON.parse(String(init.body)).design_doc.markdown
        return new Promise<Response>((resolve) => {
          resolveAutosave = resolve
        })
      }
      if (url.pathname.endsWith("/suggestions/31/accept")) {
        calls.push("accept-31")
        const firstAcceptedMarkdown = autosavedMarkdown.replace(
          "Should nested .syrus.yml discovery be automatic or opt-in?",
          "Nested .syrus.yml discovery should be automatic once a target graph exists."
        )
        return jsonResponse({
          design_doc: {
            ...openQuestionsDocDetail,
            markdown: firstAcceptedMarkdown,
            rendered_markdown: firstAcceptedMarkdown,
            canonical_revision: "open-questions-revision-2",
            suggestions: openQuestionsDocDetail.suggestions.slice(1)
          },
          suggestion: { ...openQuestionsDocDetail.suggestions[0], state: "accepted" },
          message: "Suggestion accepted."
        })
      }
      if (url.pathname.endsWith("/suggestions/32/accept")) {
        calls.push("accept-32")
        const secondAcceptedMarkdown = autosavedMarkdown
          .replace("Should nested .syrus.yml discovery be automatic or opt-in?", "Nested .syrus.yml discovery should be automatic once a target graph exists.")
          .replace("Should graders be first-class targets?", "Graders should be first-class targets with explicit ownership.")
        return jsonResponse({
          design_doc: {
            ...openQuestionsDocDetail,
            markdown: secondAcceptedMarkdown,
            rendered_markdown: secondAcceptedMarkdown,
            canonical_revision: "open-questions-revision-3",
            suggestions: openQuestionsDocDetail.suggestions.slice(2)
          },
          suggestion: { ...openQuestionsDocDetail.suggestions[1], state: "accepted" },
          message: "Suggestion accepted."
        })
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    renderSurface("/design_docs/4")
    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    // Exercise the Rich Text serializer with a Markdown heading, inline code,
    // and list items while its review decorations are still mounted.
    editor.insertAdjacentHTML("beforeend", "<p>Use the <code>target</code> command.</p>")
    fireEvent.input(editor)
    await waitFor(() => expect(calls).toEqual(["autosave"]))

    const acceptButtons = screen.getAllByRole("button", { name: "Accept" })
    fireEvent.click(acceptButtons[0])
    fireEvent.click(acceptButtons[1])
    await act(async () => Promise.resolve())
    expect(calls).toEqual(["autosave"])

    const patchRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/4" && call[1]?.method === "PATCH")
    const patchBody = JSON.parse(String(patchRequest?.[1]?.body)).design_doc
    expect(patchBody.base_revision).toBe("open-questions-revision-1")
    expect(patchBody.markdown).toContain("## Open Questions")
    expect(patchBody.markdown).toContain("- Should nested .syrus.yml discovery")
    expect(patchBody.markdown).toContain("Use the `target` command.")
    expect(patchBody.markdown).not.toContain("automatic once a target graph")
    expect(patchBody.markdown).not.toContain("data-review")
    expect(patchBody).not.toHaveProperty("visibility")
    expect(patchBody).not.toHaveProperty("state")
    expect(patchBody).not.toHaveProperty("repository_ids")
    expect(patchBody).not.toHaveProperty("collaborator_user_ids")

    resolveAutosave?.(
      jsonResponse({ design_doc: { ...openQuestionsDocDetail, markdown: patchBody.markdown, rendered_markdown: patchBody.markdown }, mode: "canonical" })
    )
    await waitFor(() => expect(calls).toEqual(["autosave", "accept-31", "accept-32"]))
    expect(screen.getByRole("textbox", { name: "Rich Text editor" })).toHaveTextContent(
      "Nested .syrus.yml discovery should be automatic once a target graph exists."
    )
    expect(screen.getByRole("textbox", { name: "Rich Text editor" })).toHaveTextContent("Use the target command.")
  })

  it.each([
    [
      "an unordered-list item",
      '<ul><li><mark data-inline-suggestion-state="pending" data-original-markdown="- item" data-serialized-original-markdown="item"><del data-review-original="true">item</del><ins data-review-decoration="true">replacement</ins></mark></li></ul>',
      "- item"
    ],
    [
      "a numbered strong item",
      '<ol><li value="5"><strong><mark data-inline-suggestion-state="pending" data-original-markdown="5. **Duration**" data-serialized-original-markdown="Duration"><del data-review-original="true">Duration</del><ins data-review-decoration="true">Timeline</ins></mark></strong></li></ol>',
      "5. **Duration**"
    ],
    [
      "a nested list item",
      '<ul><li>parent<ul><li><mark data-inline-suggestion-state="pending" data-original-markdown="- child" data-serialized-original-markdown="child"><del data-review-original="true">child</del><ins data-review-decoration="true">nested</ins></mark></li></ul></li></ul>',
      "- parent\n   - child"
    ],
    [
      "an inline suggestion inside strong text",
      '<p><strong>Keep <mark data-inline-suggestion-state="pending" data-original-markdown="this"><del data-review-original="true">this</del><ins data-review-decoration="true">that</ins></mark> bold</strong></p>',
      "**Keep this bold**"
    ],
    [
      "an inline suggestion inside emphasized text",
      '<p><em>Keep <mark data-inline-suggestion-state="pending" data-original-markdown="this"><del data-review-original="true">this</del><ins data-review-decoration="true">that</ins></mark> emphasized</em></p>',
      "*Keep this emphasized*"
    ]
  ])("serializes decorated %s in its structural context", (_label, html, expected) => {
    const editor = document.createElement("div")
    editor.contentEditable = "true"
    editor.innerHTML = html

    const markdown = wysiwygHtmlToMarkdown(editor)

    expect(markdown).toBe(expected)
    expect(markdown).not.toMatch(/- -|5\. \*\*5\.|replacement|Timeline|nested|that|data-review/)
  })

  it("preserves an inline suggestion whose literal text begins with a list marker", () => {
    const editor = document.createElement("div")
    editor.innerHTML =
      '<ul><li>Choose <mark data-inline-suggestion-state="pending" data-original-markdown="- literal" data-serialized-original-markdown="- literal"><del data-review-original="true">- literal</del><ins data-review-decoration="true">another value</ins></mark></li></ul>'

    expect(wysiwygHtmlToMarkdown(editor)).toBe("- Choose - literal")
  })

  it.each([
    ["Accept", "an unordered-list item", "- item", "- item", "- replacement"],
    ["Reject", "an unordered-list item", "- item", "- item", "- replacement"],
    ["Accept", "a numbered strong item", "5. **Duration**", "5. **Duration**", "5. **Timeline**"],
    ["Reject", "a numbered strong item", "5. **Duration**", "5. **Duration**", "5. **Timeline**"],
    ["Accept", "a nested list item", "- parent\n   - child", "- child", "- nested"],
    ["Reject", "a nested list item", "- parent\n   - child", "- child", "- nested"],
    ["Accept", "an inline suggestion inside strong text", "**Keep this bold**", "this", "that"],
    ["Reject", "an inline suggestion inside strong text", "**Keep this bold**", "this", "that"],
    ["Accept", "an inline suggestion inside emphasized text", "*Keep this emphasized*", "this", "that"],
    ["Reject", "an inline suggestion inside emphasized text", "*Keep this emphasized*", "this", "that"]
  ])("flushes a focused Rich Text edit before %s for %s", async (decision, _label, markdown, original, proposed) => {
    const startOffset = markdown.indexOf(original)
    const suggestion = {
      ...docDetail.suggestions[0],
      original_markdown: original,
      suggested_markdown: proposed,
      proposed_markdown: proposed,
      anchor: {
        ...docDetail.suggestions[0].anchor,
        start_offset: startOffset,
        end_offset: startOffset + original.length,
        last_known_start_offset: startOffset,
        last_known_end_offset: startOffset + original.length,
        selected_markdown: original,
        selected_text: original
      },
      thread: null
    }
    const detail = {
      ...docDetail,
      markdown,
      rendered_markdown: markdown,
      canonical_revision: "review-revision-1",
      threads: [],
      suggestions: [suggestion]
    }
    const calls: string[] = []
    let autosavedMarkdown = ""
    let reviewedMarkdown = ""
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1" && (!init || init.method === undefined)) return jsonResponse({ design_doc: detail })
      if (url.pathname === "/api/v1/app/design_docs/1" && init?.method === "PATCH") {
        calls.push("autosave")
        const body = JSON.parse(String(init.body)).design_doc
        autosavedMarkdown = body.markdown
        expect(body.base_revision).toBe("review-revision-1")
        return jsonResponse({
          design_doc: { ...detail, markdown: body.markdown, rendered_markdown: body.markdown, canonical_revision: "review-revision-2" },
          mode: "canonical"
        })
      }
      if (url.pathname === `/api/v1/app/design_docs/1/suggestions/9/${decision.toLowerCase()}`) {
        calls.push(decision.toLowerCase())
        reviewedMarkdown = decision === "Accept" ? autosavedMarkdown.replace(original, proposed) : autosavedMarkdown
        return jsonResponse({
          design_doc: { ...detail, markdown: reviewedMarkdown, rendered_markdown: reviewedMarkdown, canonical_revision: "review-revision-3", suggestions: [] },
          suggestion: { ...suggestion, state: decision === "Accept" ? "accepted" : "rejected" },
          message: `Suggestion ${decision.toLowerCase()}ed.`
        })
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    renderSurface("/design_docs/1")
    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const button = screen.getByRole("button", { name: decision })
    editor.insertAdjacentHTML("beforeend", "<p>Unsaved user edit</p>")
    editor.focus()
    button.focus()
    fireEvent.click(button)

    await waitFor(() => expect(calls).toEqual(["autosave", decision.toLowerCase()]))
    expect(autosavedMarkdown).toBe(`${markdown}\n\nUnsaved user edit`)
    expect(autosavedMarkdown).not.toMatch(/- -|5\. \*\*5\.|replacement|Timeline|nested|that|data-review/)
    expect(fetchSpy).toHaveBeenCalledWith(`/api/v1/app/design_docs/1/suggestions/9/${decision.toLowerCase()}`, expect.objectContaining({ method: "POST" }))
    await waitFor(() => expect(wysiwygHtmlToMarkdown(editor)).toBe(reviewedMarkdown))
  })

  it.each(["Accept", "Reject"])("suppresses the Rich Text blur autosave when clicking %s", async (decision) => {
    const fetchSpy = mockFetch()
    const rendered = renderSurface("/design_docs/1")
    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const button = screen.getByRole("button", { name: decision })
    const preview = editor.querySelector<HTMLElement>("[data-inline-suggestion-state]")!
    preview.dataset.originalMarkdown = "**gamma**"

    vi.useFakeTimers({ shouldAdvanceTime: true })
    editor.focus()
    fireEvent.pointerDown(button)
    fireEvent.blur(editor, { relatedTarget: button })
    fireEvent.click(button)

    const endpoint = `/api/v1/app/design_docs/1/suggestions/9/${decision.toLowerCase()}`
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith(endpoint, expect.objectContaining({ method: "POST" })))
    await act(async () => vi.runOnlyPendingTimersAsync())
    expect(fetchSpy.mock.calls.some((call) => String(call[0]) === "/api/v1/app/design_docs/1" && call[1]?.method === "PATCH")).toBe(false)
    rendered.unmount()
  })

  it("resets draft editor state when opening a different focused design doc route", async () => {
    mockFetch()
    const first = renderSurface("/design_docs/1")

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const firstEditor = screen.getByRole("textbox", { name: "Markdown editor" })
    fireEvent.change(firstEditor, { target: { value: "Unsaved first doc edits" } })
    first.unmount()

    renderSurface("/design_docs/2")

    expect(await screen.findByRole("textbox", { name: "Rich Text editor" })).toHaveTextContent("Second document body")
    expect(screen.getByRole("textbox", { name: "Design doc title" })).toHaveValue("Billing design")
  })

  it("preserves active filters when selecting a design doc", async () => {
    mockFetch()
    renderSurface("/design_docs?q=eyJhbmQiOltdfQ%3D%3D")

    fireEvent.click(await screen.findByRole("link", { name: /DOC-2 Billing design/ }))

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    expect(screen.getByRole("textbox", { name: "Markdown editor" })).toHaveValue("Second document body")
    expect(screen.getByTestId("location")).toHaveTextContent("/design_docs/2?q=eyJhbmQiOltdfQ%3D%3D")
  })

  it("switches editor tabs without losing unsaved local edits", async () => {
    mockFetch()
    renderSurface("/design_docs/1")

    const richTextTab = await screen.findByRole("tab", { name: "Rich Text" })
    const markdownTab = screen.getByRole("tab", { name: "Markdown" })

    expect(richTextTab).toHaveAttribute("aria-selected", "true")
    fireEvent.click(markdownTab)
    const markdownEditor = screen.getByRole("textbox", { name: "Markdown editor" })
    fireEvent.change(markdownEditor, { target: { value: "Unsaved **local** edits" } })
    fireEvent.click(richTextTab)

    expect(richTextTab).toHaveAttribute("aria-selected", "true")
    const richTextEditor = screen.getByRole("textbox", { name: "Rich Text editor" })
    expect(richTextEditor).toHaveTextContent("Unsaved local edits")
    expect(richTextEditor).not.toHaveTextContent("**local**")

    richTextEditor.textContent = "Edited from Rich Text"
    fireEvent.input(richTextEditor)
    fireEvent.click(markdownTab)

    expect(screen.getByRole("textbox", { name: "Markdown editor" })).toHaveValue("Edited from Rich Text")
  })

  it("renders the documented Markdown command set in the Rich Text editor without activating raw HTML", async () => {
    mockFetch()
    const { container } = renderSurface("/design_docs/1")
    const markdown = [
      "#### Scope",
      "",
      "> Quote **important** context.",
      "",
      "| Feature | Status |",
      "| --- | --- |",
      "| `code` | ~~removed~~ |",
      "",
      "1. First",
      "   - Nested",
      "2. Second",
      "",
      "---",
      "",
      "Plain *italic*, **bold**, `inline`, [link](https://example.test), and ~~strike~~.",
      "",
      "```ts",
      "<script>alert('x')</script>",
      "```"
    ].join("\n")

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    fireEvent.change(screen.getByRole("textbox", { name: "Markdown editor" }), { target: { value: markdown } })
    fireEvent.click(screen.getByRole("tab", { name: "Rich Text" }))

    const editor = screen.getByRole("textbox", { name: "Rich Text editor" })
    expect(within(editor).getByRole("heading", { level: 4, name: "Scope" })).toBeInTheDocument()
    expect(editor.querySelector("blockquote strong")).toHaveTextContent("important")
    expect(within(editor).getByRole("columnheader", { name: "Feature" })).toHaveTextContent("Feature")
    expect(editor.querySelector("table code")).toHaveTextContent("code")
    expect(editor.querySelector("table del")).toHaveTextContent("removed")
    expect(editor.querySelector("ol > li > ul")).toHaveTextContent("Nested")
    expect(within(editor).getByRole("separator")).toBeInTheDocument()
    expect(editor.querySelector("em")).toHaveTextContent("italic")
    expect(editor.querySelector("strong")).toHaveTextContent("important")
    expect(editor.querySelector("p code")).toHaveTextContent("inline")
    expect(within(editor).getByRole("link", { name: "link" })).toHaveAttribute("href", "https://example.test")
    expect(editor.querySelector("p del")).toHaveTextContent("strike")
    expect(editor.querySelector("pre code")).toHaveTextContent("<script>alert('x')</script>")
    expect(container.querySelector("script")).toBeNull()

    fireEvent.input(editor)
    fireEvent.click(screen.getByRole("tab", { name: "Markdown" }))
    expect(screen.getByRole("textbox", { name: "Markdown editor" })).toHaveValue(markdown)
  })

  it("renders loose fenced code info strings and bare heading markers in Rich Text", async () => {
    const markdown = [
      "```c++",
      "int main() {}",
      "```",
      "",
      "```c#",
      "class Program {}",
      "```",
      "",
      '```js title="x.js"',
      "console.log('ok')",
      "```",
      "",
      "````",
      "```",
      "````",
      "",
      "> ```ts {1,3}",
      "> const enabled = true",
      "> ```",
      "",
      "# ",
      "",
      "## ",
      "",
      "Body"
    ].join("\n")
    mockFetch(docWithMarkdown(markdown))
    renderSurface("/design_docs/1")

    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const codeBlocks = Array.from(editor.querySelectorAll("pre code")).map((code) => code.textContent)
    const paragraphs = Array.from(editor.querySelectorAll("p")).map((paragraph) => paragraph.textContent)

    expect(codeBlocks).toEqual(["int main() {}", "class Program {}", "console.log('ok')", "```", "const enabled = true"])
    expect(editor.querySelector("pre[data-code-language='c++']")).toBeInTheDocument()
    expect(editor.querySelector("pre[data-code-language='c#']")).toBeInTheDocument()
    expect(editor.querySelector("pre[data-code-language='js']")).toBeInTheDocument()
    expect(editor.querySelector("blockquote pre[data-code-language='ts'] code")).toHaveTextContent("const enabled = true")
    expect(paragraphs).toEqual(["#", "##", "Body"])
    expect(within(editor).queryByRole("heading", { level: 1 })).not.toBeInTheDocument()
    expect(within(editor).queryByRole("heading", { level: 2 })).not.toBeInTheDocument()
  })

  it("lets owners switch between Edit and Suggest change modes", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByRole("textbox", { name: "Rich Text editor" })
    const changeMode = screen.getByRole("group", { name: "Change mode" })
    const editButton = within(changeMode).getByRole("button", { name: "Edit" })
    const suggestButton = within(changeMode).getByRole("button", { name: "Suggest" })

    expect(editButton).toHaveAttribute("aria-pressed", "true")
    expect(suggestButton).toHaveAttribute("aria-pressed", "false")
    expect(screen.getByRole("button", { name: "Save" })).toBeInTheDocument()
    expect(screen.queryByRole("textbox", { name: "Change summary" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("tab", { name: "Markdown" }))
    fireEvent.change(screen.getByRole("textbox", { name: "Markdown editor" }), { target: { value: "Owner direct edit" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))
    expect(screen.getByRole("textbox", { name: "Change summary" })).toHaveAttribute("placeholder", "Optional change summary")
    fireEvent.change(screen.getByRole("textbox", { name: "Change summary" }), { target: { value: "Checkpoint notes" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1", expect.objectContaining({ method: "PATCH" })))
    const checkpointRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1" && call[1]?.method === "PATCH")
    expect(JSON.parse(String(checkpointRequest?.[1]?.body))).toMatchObject({
      design_doc: { markdown: "Owner direct edit", checkpoint: true, change_summary: "Checkpoint notes" }
    })

    fireEvent.click(suggestButton)
    expect(suggestButton).toHaveAttribute("aria-pressed", "true")
    expect(screen.getByRole("button", { name: "Suggest changes" })).toBeInTheDocument()
    fireEvent.change(screen.getByRole("textbox", { name: "Markdown editor" }), { target: { value: "Owner suggested edit" } })
    fireEvent.click(screen.getByRole("button", { name: "Suggest changes" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/suggestions", expect.objectContaining({ method: "POST" })))
    const suggestionRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1/suggestions")
    expect(JSON.parse(String(suggestionRequest?.[1]?.body))).toMatchObject({
      suggestion: { original_markdown: "Alpha beta gamma", proposed_markdown: "Owner suggested edit" }
    })
  })

  it("lets owners archive a design doc from the title bar", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByRole("textbox", { name: "Rich Text editor" })
    fireEvent.click(screen.getByRole("button", { name: "Archive" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1", expect.objectContaining({ method: "PATCH" })))
    const archiveRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1" && call[1]?.method === "PATCH")
    expect(JSON.parse(String(archiveRequest?.[1]?.body))).toMatchObject({
      design_doc: { state: "archived" }
    })
    expect(await screen.findByText("This design doc is archived. Content, comments, suggestions, and reviews are read only.")).toBeInTheDocument()
  })

  it("refreshes metadata and permissions after a delta-only controls response", async () => {
    let detail = docDetail
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1" && init?.method === "PATCH") {
        detail = { ...docDetail, state: "archived", canonical_revision: "revision-2", permissions: archivedDocDetail.permissions }
        return jsonResponse({ canonical_revision: "revision-2", mode: "canonical", message: "Design doc metadata updated." })
      }
      if (url.pathname === "/api/v1/app/design_docs/1") return jsonResponse({ design_doc: detail })
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })
    renderSurface("/design_docs/1")

    await screen.findByRole("textbox", { name: "Rich Text editor" })
    fireEvent.click(screen.getByRole("button", { name: "Archive" }))

    expect(await screen.findByRole("button", { name: "Unarchive" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Archive" })).not.toBeInTheDocument()
    expect(screen.getByRole("textbox", { name: "Rich Text editor" })).toHaveAttribute("contenteditable", "false")
    expect(screen.queryByRole("button", { name: "Accept" })).not.toBeInTheDocument()
  })

  it("renders archived docs as read-only without edit, comment, or review controls", async () => {
    mockFetch()
    renderSurface("/design_docs/5")

    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    expect(editor).toHaveAttribute("contenteditable", "false")
    expect(screen.getByText("This design doc is archived. Content, comments, suggestions, and reviews are read only.")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Archive" })).not.toBeInTheDocument()
    expect(screen.getByRole("button", { name: "Unarchive" })).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Save" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Accept" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Reject" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Resolve" })).not.toBeInTheDocument()
    expect(screen.queryByRole("textbox", { name: "Reply to thread 7" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("tab", { name: "Markdown" }))
    const markdown = screen.getByRole("textbox", { name: "Markdown editor" })
    expect(markdown).toHaveAttribute("readonly")
    expect(screen.getByText("Read only")).toBeInTheDocument()
  })

  it("lets owners unarchive an archived design doc from the mobile title bar overflow menu", async () => {
    const fetchSpy = mockFetch()
    mockMobileViewport()
    renderSurface("/design_docs/5")

    const titleBar = await screen.findByRole("region", { name: "Design doc title bar" })
    expect(within(titleBar).queryByRole("button", { name: "Unarchive" })).not.toBeInTheDocument()

    fireEvent.click(within(titleBar).getByRole("button", { name: "More actions" }))
    const menu = within(titleBar).getByTestId("design-doc-title-bar-menu")
    expect(within(menu).queryByRole("button", { name: "Archive" })).not.toBeInTheDocument()
    fireEvent.click(within(menu).getByRole("button", { name: "Unarchive" }))

    await waitFor(() => {
      const unarchiveRequest = fetchSpy.mock.calls.find(
        (call) =>
          String(call[0]) === "/api/v1/app/design_docs/5" && call[1]?.method === "PATCH" && JSON.parse(String(call[1]?.body)).design_doc?.state === "draft"
      )
      expect(unarchiveRequest).toBeTruthy()
    })
    expect(await screen.findByRole("button", { name: "Archive" })).toBeInTheDocument()
    expect(screen.queryByText("This design doc is archived. Content, comments, suggestions, and reviews are read only.")).not.toBeInTheDocument()
  })

  it("uses the shared temporary toast for design doc notices", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByRole("textbox", { name: "Rich Text editor" })
    fireEvent.click(screen.getByRole("tab", { name: "Markdown" }))
    fireEvent.change(screen.getByRole("textbox", { name: "Markdown editor" }), { target: { value: "Owner direct edit" } })
    fireEvent.click(screen.getByRole("button", { name: "Save" }))
    fireEvent.click(screen.getByRole("button", { name: "Save" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1", expect.objectContaining({ method: "PATCH" })))
    const toast = screen.getAllByRole("status").find((element) => element.textContent?.includes("Design doc saved."))
    expect(toast).toBeDefined()
    expect(screen.getByRole("button", { name: "Dismiss notification" })).toBeInTheDocument()

    await act(async () => {
      await vi.runOnlyPendingTimersAsync()
    })

    await waitFor(() => expect(screen.queryByText("Design doc saved.")).not.toBeInTheDocument())
  })

  it("does not autosave a whole-document suggestion when owners only toggle change modes", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByRole("textbox", { name: "Rich Text editor" })
    const changeMode = screen.getByRole("group", { name: "Change mode" })
    const editButton = within(changeMode).getByRole("button", { name: "Edit" })
    const suggestButton = within(changeMode).getByRole("button", { name: "Suggest" })

    vi.useFakeTimers()
    fireEvent.click(suggestButton)
    expect(suggestButton).toHaveAttribute("aria-pressed", "true")
    fireEvent.click(editButton)
    expect(editButton).toHaveAttribute("aria-pressed", "true")

    await act(async () => vi.runOnlyPendingTimersAsync())

    expect(fetchSpy.mock.calls.some((call) => String(call[0]) === "/api/v1/app/design_docs/1/suggestions" && call[1]?.method === "POST")).toBe(false)
  })

  it("runs formatting toolbar commands against Markdown and persists Suggest mode as a suggestion", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByRole("textbox", { name: "Rich Text editor" })
    const changeMode = screen.getByRole("group", { name: "Change mode" })
    fireEvent.click(within(changeMode).getByRole("button", { name: "Suggest" }))
    fireEvent.click(screen.getByRole("tab", { name: "Markdown" }))
    const editor = screen.getByRole("textbox", { name: "Markdown editor" }) as HTMLTextAreaElement
    editor.setSelectionRange(6, 10)
    fireEvent.mouseUp(editor)
    fireEvent.click(screen.getByRole("button", { name: "Bold" }))

    await waitFor(() => expect(editor).toHaveValue("Alpha **beta** gamma"))
    fireEvent.click(screen.getByRole("button", { name: "Suggest changes" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/suggestions", expect.objectContaining({ method: "POST" })))
    const suggestionRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1/suggestions")
    expect(JSON.parse(String(suggestionRequest?.[1]?.body))).toMatchObject({
      suggestion: {
        original_markdown: "Alpha beta gamma",
        proposed_markdown: "Alpha **beta** gamma"
      }
    })
  })

  it("visibly applies formatting toolbar commands while the Rich Text editor stays focused", async () => {
    mockFetch()
    renderSurface("/design_docs/1")

    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    fireEvent.click(screen.getByRole("button", { name: "Bold" }))

    await waitFor(() => expect(within(editor).getByText("text").closest("strong")).not.toBeNull())
    fireEvent.click(screen.getByRole("tab", { name: "Markdown" }))
    expect(screen.getByRole("textbox", { name: "Markdown editor" })).toHaveValue("**text**Alpha beta gamma")
  })

  it("applies toolbar block dropdown and More menu insert commands while keeping Rich Text synchronized", async () => {
    mockFetch()
    renderSurface("/design_docs/1")

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const editor = screen.getByRole("textbox", { name: "Markdown editor" }) as HTMLTextAreaElement
    fireEvent.change(editor, { target: { value: "Alpha\nbeta\ngamma" } })
    editor.setSelectionRange(6, 10)
    fireEvent.mouseUp(editor)
    fireEvent.change(screen.getByRole("combobox", { name: "Block type" }), { target: { value: "heading_2" } })

    await waitFor(() => expect(editor).toHaveValue("Alpha\n## beta\ngamma"))
    expect(screen.getByRole("combobox", { name: "Block type" })).toHaveValue("heading_2")

    editor.setSelectionRange(editor.value.length, editor.value.length)
    fireEvent.mouseUp(editor)
    fireEvent.click(screen.getByRole("button", { name: "More formatting" }))
    fireEvent.click(screen.getByRole("menuitem", { name: "Divider" }))

    await waitFor(() => expect(editor).toHaveValue("Alpha\n## beta\ngamma\n\n---"))
    fireEvent.click(screen.getByRole("tab", { name: "Rich Text" }))
    expect(within(screen.getByRole("textbox", { name: "Rich Text editor" })).getByRole("separator")).toBeInTheDocument()
  })

  it("collapses list controls into the formatting overflow menu on narrow viewports", async () => {
    mockMobileViewport()
    mockFetch()
    renderSurface("/design_docs/1")

    fireEvent.click(await screen.findByRole("button", { name: "Edit" }))
    await screen.findByRole("textbox", { name: "Rich Text editor" })
    expect(screen.queryByRole("group", { name: "List formatting" })).not.toBeInTheDocument()
    fireEvent.click(screen.getByRole("button", { name: "More formatting" }))

    expect(screen.getByRole("menuitem", { name: "Bulleted list" })).toBeInTheDocument()
    expect(screen.getByRole("menuitem", { name: "Numbered list" })).toBeInTheDocument()
    expect(screen.getByTestId("design-doc-formatting-toolbar")).not.toHaveClass("overflow-x-auto")
    expect(screen.getByTestId("design-doc-formatting-toolbar-scroll")).toHaveClass("overflow-x-auto")
    expect(screen.getByRole("menu").parentElement).toHaveClass("relative")
  })

  it("pins the formatting toolbar while the design doc page scrolls", async () => {
    mockFetch()
    const { container } = renderSurface("/design_docs/1")

    await screen.findByRole("textbox", { name: "Rich Text editor" })
    const toolbar = screen.getByTestId("design-doc-formatting-toolbar")
    const editorPanel = toolbar.parentElement

    expect(toolbar).toHaveClass("sticky", "top-0", "max-lg:top-14", "z-20")
    expect(editorPanel).toHaveClass("overflow-visible")
    expect(container.querySelector(".overflow-hidden [data-testid='design-doc-formatting-toolbar']")).toBeNull()
  })

  it("dismisses the formatting overflow menu with outside pointer input or Escape", async () => {
    mockFetch()
    renderSurface("/design_docs/1")

    const editor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const moreButton = screen.getByRole("button", { name: "More formatting" })
    fireEvent.click(moreButton)
    expect(screen.getByRole("menu")).toBeInTheDocument()

    fireEvent.pointerDown(editor)
    expect(screen.queryByRole("menu")).not.toBeInTheDocument()

    fireEvent.click(moreButton)
    expect(screen.getByRole("menu")).toBeInTheDocument()
    fireEvent.keyDown(window, { key: "Escape" })
    expect(screen.queryByRole("menu")).not.toBeInTheDocument()
  })

  it("disables formatting commands that would rewrite protected Markdown spans", async () => {
    mockFetch()
    renderSurface("/design_docs/1")

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const editor = screen.getByRole("textbox", { name: "Markdown editor" }) as HTMLTextAreaElement
    fireEvent.change(editor, { target: { value: "Alpha `beta` gamma" } })
    editor.setSelectionRange(7, 11)
    fireEvent.mouseUp(editor)

    expect(screen.getByRole("button", { name: "Bold" })).toBeDisabled()
    expect(screen.getByRole("button", { name: "Inline code" })).toBeDisabled()
  })

  it("renders title-bar controls for repositories, sharing, and far-right versions", async () => {
    const fetchSpy = mockFetch()
    Object.assign(navigator, {
      clipboard: { writeText: vi.fn().mockResolvedValue(undefined) }
    })
    renderSurface("/design_docs/1")

    const titleBar = await screen.findByRole("region", { name: "Design doc title bar" })
    expect(within(titleBar).getByRole("textbox", { name: "Design doc title" })).toHaveValue("Checkout design")
    const copySlugButton = within(titleBar).getByRole("button", { name: "Copy DOC-1 to clipboard" })
    expect(copySlugButton).toBeInTheDocument()
    expect(within(titleBar).getByText("private")).toBeInTheDocument()
    expect(within(titleBar).getByText("draft")).toBeInTheDocument()
    expect(within(titleBar).getByText("acme/widgets")).toBeInTheDocument()
    expect(within(titleBar).getByRole("button", { name: "Add repository" })).toBeInTheDocument()
    expect(within(titleBar).getByRole("button", { name: "Share" })).toBeInTheDocument()
    expect(within(titleBar).getByRole("combobox", { name: "Version selection" })).toHaveClass("ml-auto")

    fireEvent.click(within(titleBar).getByRole("button", { name: "Add repository" }))
    expect(within(titleBar).getByRole("listbox", { name: "Repository associations" })).toBeInTheDocument()

    fireEvent.click(within(titleBar).getByRole("button", { name: "Share" }))
    expect(within(titleBar).getByRole("combobox", { name: "Share visibility" })).toBeInTheDocument()
    expect(within(titleBar).getByRole("textbox", { name: "Collaborator user IDs" })).toHaveValue("2")

    const versionSelect = within(titleBar).getByRole("combobox", { name: "Version selection" })
    fireEvent.focus(versionSelect)
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/versions", expect.objectContaining({ credentials: "same-origin" })))
    await within(titleBar).findByRole("option", { name: "v1 - Initial" })
    fireEvent.change(versionSelect, { target: { value: "1" } })

    await waitFor(() => expect(screen.getByRole("textbox", { name: "Rich Text editor" })).toHaveTextContent("Historical body"))

    fireEvent.click(copySlugButton)
    expect(navigator.clipboard.writeText).toHaveBeenCalledWith("DOC-1")
  })

  it("clamps the share popup inside the viewport when the title bar wraps", async () => {
    mockFetch()
    renderSurface("/chats/237")

    const titleBar = await screen.findByRole("region", { name: "Design doc title bar" })
    vi.spyOn(titleBar, "getBoundingClientRect").mockReturnValue({
      bottom: 360,
      height: 142,
      left: 1364,
      right: 2018,
      top: 218,
      width: 654,
      x: 1364,
      y: 218,
      toJSON: () => ({})
    } as DOMRect)
    fireEvent.click(within(titleBar).getByRole("button", { name: "More actions" }))
    const shareButton = within(titleBar).getByRole("button", { name: "Share" })
    vi.spyOn(shareButton, "getBoundingClientRect").mockReturnValue({
      bottom: 350,
      height: 32,
      left: 1400,
      right: 1456,
      top: 318,
      width: 56,
      x: 1400,
      y: 318,
      toJSON: () => ({})
    } as DOMRect)

    fireEvent.click(shareButton)

    const shareMenu = screen.getByTestId("design-doc-share-menu")
    const menuLeft = Number.parseFloat(shareMenu.style.left)
    const menuWidth = Number.parseFloat(shareMenu.style.width)
    expect(shareMenu).toHaveClass("z-40")
    expect(menuLeft).toBeGreaterThanOrEqual(16)
    expect(menuLeft + menuWidth).toBeLessThanOrEqual(window.innerWidth - 16)
  })

  it("collapses the title bar to title, Edit, and an overflow menu in narrow view, and keeps the full row otherwise", async () => {
    mockFetch()
    const narrowRender = renderSurface("/chats/237")

    const narrowTitleBar = await screen.findByRole("region", { name: "Design doc title bar" })
    expect(within(narrowTitleBar).getByText("Checkout design")).toBeInTheDocument()
    expect(within(narrowTitleBar).queryByRole("textbox", { name: "Design doc title" })).not.toBeInTheDocument()
    expect(within(narrowTitleBar).getByRole("link", { name: "Edit" })).toBeInTheDocument()
    expect(within(narrowTitleBar).getByRole("button", { name: "More actions" })).toBeInTheDocument()
    expect(within(narrowTitleBar).queryByText("private")).not.toBeInTheDocument()
    expect(within(narrowTitleBar).queryByText("draft")).not.toBeInTheDocument()
    expect(within(narrowTitleBar).queryByRole("button", { name: "Share" })).not.toBeInTheDocument()
    expect(within(narrowTitleBar).queryByRole("button", { name: "Archive" })).not.toBeInTheDocument()
    expect(within(narrowTitleBar).queryByRole("button", { name: "Save" })).not.toBeInTheDocument()
    expect(within(narrowTitleBar).queryByRole("combobox", { name: "Version selection" })).not.toBeInTheDocument()

    fireEvent.click(within(narrowTitleBar).getByRole("button", { name: "More actions" }))
    const narrowMenu = within(narrowTitleBar).getByTestId("design-doc-title-bar-menu")
    expect(within(narrowMenu).getByText("private")).toBeInTheDocument()
    expect(within(narrowMenu).getByText("draft")).toBeInTheDocument()
    expect(within(narrowMenu).getByText("acme/widgets")).toBeInTheDocument()
    expect(within(narrowMenu).getByRole("button", { name: "Add repository" })).toBeInTheDocument()
    expect(within(narrowMenu).getByRole("button", { name: "Share" })).toBeInTheDocument()
    expect(within(narrowMenu).getByRole("button", { name: "Archive" })).toBeInTheDocument()
    expect(within(narrowMenu).getByRole("button", { name: "Save" })).toBeInTheDocument()
    expect(within(narrowMenu).getByRole("combobox", { name: "Version selection" })).toBeInTheDocument()
    narrowRender.unmount()

    renderSurface("/design_docs/1")
    const wideBar = await screen.findByRole("region", { name: "Design doc title bar" })
    expect(within(wideBar).getByRole("textbox", { name: "Design doc title" })).toBeInTheDocument()
    expect(within(wideBar).getByText("private")).toBeInTheDocument()
    expect(within(wideBar).getByText("draft")).toBeInTheDocument()
    expect(within(wideBar).getByRole("button", { name: "Share" })).toBeInTheDocument()
    expect(within(wideBar).getByRole("button", { name: "Archive" })).toBeInTheDocument()
    expect(within(wideBar).getByRole("button", { name: "Save" })).toBeInTheDocument()
    expect(within(wideBar).getByRole("combobox", { name: "Version selection" })).toBeInTheDocument()
    expect(within(wideBar).queryByRole("button", { name: "More actions" })).not.toBeInTheDocument()
    expect(within(wideBar).queryByRole("link", { name: "Edit" })).not.toBeInTheDocument()
  })

  it("shares, saves, and archives a design doc from inside the narrow title bar overflow menu", async () => {
    const fetchSpy = mockFetch()
    mockMobileViewport()
    renderSurface("/design_docs/1")

    const titleBar = await screen.findByRole("region", { name: "Design doc title bar" })
    fireEvent.click(within(titleBar).getByRole("button", { name: "Edit" }))
    await screen.findByRole("toolbar", { name: "Formatting toolbar" })

    fireEvent.click(within(titleBar).getByRole("button", { name: "More actions" }))
    const menu = within(titleBar).getByTestId("design-doc-title-bar-menu")

    fireEvent.click(within(menu).getByRole("button", { name: "Share" }))
    fireEvent.change(within(menu).getByRole("combobox", { name: "Share visibility" }), { target: { value: "public" } })

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1", expect.objectContaining({ method: "PATCH" })))
    const visibilityRequest = fetchSpy.mock.calls.find(
      (call) =>
        String(call[0]) === "/api/v1/app/design_docs/1" && call[1]?.method === "PATCH" && JSON.parse(String(call[1]?.body)).design_doc?.visibility === "public"
    )
    expect(visibilityRequest).toBeTruthy()

    fireEvent.click(within(menu).getByRole("button", { name: "Save" }))
    expect(screen.getByRole("textbox", { name: "Change summary" })).toBeInTheDocument()
    fireEvent.click(within(menu).getByRole("button", { name: "Save" }))

    await waitFor(() => {
      const saveRequest = fetchSpy.mock.calls.find(
        (call) =>
          String(call[0]) === "/api/v1/app/design_docs/1" && call[1]?.method === "PATCH" && JSON.parse(String(call[1]?.body)).design_doc?.checkpoint === true
      )
      expect(saveRequest).toBeTruthy()
    })

    fireEvent.click(within(menu).getByRole("button", { name: "Archive" }))

    await waitFor(() => {
      const archiveRequest = fetchSpy.mock.calls.find(
        (call) =>
          String(call[0]) === "/api/v1/app/design_docs/1" && call[1]?.method === "PATCH" && JSON.parse(String(call[1]?.body)).design_doc?.state === "archived"
      )
      expect(archiveRequest).toBeTruthy()
    })
    expect(await screen.findByText("This design doc is archived. Content, comments, suggestions, and reviews are read only.")).toBeInTheDocument()
  })

  it("changes the viewed design doc version from inside the narrow title bar overflow menu", async () => {
    const fetchSpy = mockFetch()
    mockMobileViewport()
    renderSurface("/design_docs/1")

    const titleBar = await screen.findByRole("region", { name: "Design doc title bar" })
    fireEvent.click(within(titleBar).getByRole("button", { name: "More actions" }))
    const menu = within(titleBar).getByTestId("design-doc-title-bar-menu")

    const versionSelect = within(menu).getByRole("combobox", { name: "Version selection" })
    fireEvent.focus(versionSelect)
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/versions", expect.objectContaining({ credentials: "same-origin" })))
    await within(menu).findByRole("option", { name: "v1 - Initial" })
    fireEvent.change(versionSelect, { target: { value: "1" } })

    await waitFor(() => expect(screen.getByRole("region", { name: "Design doc content" })).toHaveTextContent("Historical body"))
  })

  it("reviews suggestions and exposes version history from the title bar", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/1")

    await screen.findByText("Use newer name")
    fireEvent.click(screen.getByRole("button", { name: "Accept" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/suggestions/9/accept", expect.objectContaining({ method: "POST" })))
    fireEvent.focus(screen.getByRole("combobox", { name: "Version selection" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/versions", expect.objectContaining({ credentials: "same-origin" })))
  })

  it("renders pending suggestions inline in Markdown and Rich Text without changing canonical markdown", async () => {
    mockFetch()
    const { container } = renderSurface("/design_docs/1")

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const markdownEditor = screen.getByRole("textbox", { name: "Markdown editor" })
    expect(markdownEditor).toHaveValue("Alpha beta gamma")
    const markdownSuggestion = container.querySelector("[data-inline-suggestion-state='pending']")
    expect(markdownSuggestion?.querySelector("del")).toHaveTextContent("gamma")
    expect(markdownSuggestion?.querySelector("ins")).toHaveTextContent("delta")
    expect(markdownSuggestion?.querySelector("del")).toHaveClass("text-warning")
    expect(markdownSuggestion?.querySelector("ins")).toHaveClass("text-success")

    fireEvent.click(screen.getByRole("tab", { name: "Rich Text" }))
    const wysiwygEditor = screen.getByRole("textbox", { name: "Rich Text editor" })
    const wysiwygSuggestion = wysiwygEditor.querySelector("[data-inline-suggestion-state='pending']")
    expect(wysiwygSuggestion?.querySelector("del")).toHaveTextContent("gamma")
    expect(wysiwygSuggestion?.querySelector("ins")).toHaveTextContent("delta")

    fireEvent.input(wysiwygEditor)
    fireEvent.click(screen.getByRole("tab", { name: "Markdown" }))
    expect(screen.getByRole("textbox", { name: "Markdown editor" })).toHaveValue("Alpha beta gamma")
  })

  it("renders sentence replacements as coherent deleted and added blocks", async () => {
    const original = "The workflow starts queued. It then runs graders."
    const proposed = "The workflow starts immediately. Graders run after setup."
    mockFetch(docWithSuggestion(original, proposed))
    const { container } = renderSurface("/design_docs/1")

    const wysiwygEditor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const suggestion = wysiwygEditor.querySelector("[data-inline-suggestion-state='pending']")
    expect(suggestion?.querySelector("del")).toHaveTextContent(original)
    expect(suggestion?.querySelector("ins")).toHaveTextContent(proposed)
    expect(suggestion?.querySelector("del")).toHaveClass("block", "text-warning")
    expect(suggestion?.querySelector("ins")).toHaveClass("block", "text-success")

    fireEvent.click(screen.getByRole("tab", { name: "Markdown" }))
    const markdownSuggestion = container.querySelector("[data-testid='markdown-highlight-mirror'] [data-inline-suggestion-state='pending']")
    expect(markdownSuggestion?.querySelector("del")).toHaveTextContent(original)
    expect(markdownSuggestion?.querySelector("ins")).toHaveTextContent(proposed)
  })

  it("keeps bullet item replacements together instead of splicing list fragments", async () => {
    const original = "- Backlogged Jobs keep no owner claim.\n- Active Jobs claim one workflow slot."
    const proposed = "- Backlogged Jobs keep their intent lock.\n- Active Jobs claim one runtime unit."
    mockFetch(docWithSuggestion(original, proposed))
    renderSurface("/design_docs/1")

    const wysiwygEditor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const suggestions = wysiwygEditor.querySelectorAll("[data-inline-suggestion-state='pending']")
    expect(suggestions).toHaveLength(1)
    expect(suggestions[0].tagName).toBe("DIV")
    expect(within(wysiwygEditor).queryByRole("listitem")).not.toBeInTheDocument()
    expect(suggestions[0].querySelector("del")?.textContent).toBe(original)
    expect(suggestions[0].querySelector("ins")?.textContent).toBe(proposed)
  })

  it("renders block-level replacements as one old block followed by one new block", async () => {
    const original = "The owner reviews suggested edits.\n\nThe collaborator keeps working from the draft."
    const proposed = "The owner reviews the consolidated proposal.\n\nThe collaborator sees the accepted revision."
    mockFetch(docWithSuggestion(original, proposed))
    renderSurface("/design_docs/1")

    const wysiwygEditor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const suggestions = wysiwygEditor.querySelectorAll("[data-inline-suggestion-state='pending']")
    expect(suggestions).toHaveLength(1)
    expect(suggestions[0].tagName).toBe("DIV")
    expect(wysiwygEditor.querySelectorAll("p")).toHaveLength(0)
    expect(suggestions[0].querySelector("del")?.textContent).toBe(original)
    expect(suggestions[0].querySelector("ins")?.textContent).toBe(proposed)
    expect(suggestions[0].querySelector("del")).toHaveClass("whitespace-pre-wrap")
    expect(suggestions[0].querySelector("ins")).toHaveClass("whitespace-pre-wrap")
  })

  it("keeps small phrase replacements fine-grained", async () => {
    const original = "Use the cached workspace snapshot"
    const proposed = "Use the shared workspace snapshot"
    mockFetch(docWithSuggestion(original, proposed))
    renderSurface("/design_docs/1")

    const wysiwygEditor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const suggestion = wysiwygEditor.querySelector("[data-inline-suggestion-state='pending']")
    expect(suggestion).toHaveTextContent("Use the cachedshared workspace snapshot")
    expect(suggestion?.querySelector("del")).toHaveTextContent("cached")
    expect(suggestion?.querySelector("ins")).toHaveTextContent("shared")
    expect(suggestion?.querySelector("del")).not.toHaveClass("block")
    expect(suggestion?.querySelector("ins")).not.toHaveClass("block")
  })

  it("falls back to whole-block rendering for large inline suggestions", async () => {
    const original = Array.from({ length: 420 }, (_, index) => `old${index}`).join(" ")
    const proposed = Array.from({ length: 420 }, (_, index) => `new${index}`).join(" ")
    mockFetch(docWithSuggestion(original, proposed))
    renderSurface("/design_docs/1")

    const wysiwygEditor = await screen.findByRole("textbox", { name: "Rich Text editor" })
    const suggestion = wysiwygEditor.querySelector("[data-inline-suggestion-state='pending']")
    expect(suggestion?.querySelector("del")).toHaveTextContent(original)
    expect(suggestion?.querySelector("ins")).toHaveTextContent(proposed)
    expect(suggestion?.querySelector("del")).toHaveClass("block")
    expect(suggestion?.querySelector("ins")).toHaveClass("block")
  })

  it("keeps Markdown inline rendering synchronized with textarea scrolling", async () => {
    mockFetch()
    const { container } = renderSurface("/design_docs/1")

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const markdownEditor = screen.getByRole("textbox", { name: "Markdown editor" }) as HTMLTextAreaElement
    const mirror = container.querySelector("[data-testid='markdown-highlight-mirror']")
    expect(mirror).not.toBeNull()

    markdownEditor.scrollTop = 144
    fireEvent.scroll(markdownEditor)

    expect(mirror).toHaveStyle({ transform: "translateY(-144px)" })
  })

  it("shows review-only suggestion state for non-owners without direct-commit affordances", async () => {
    const fetchSpy = mockFetch()
    renderSurface("/design_docs/3")

    expect(await screen.findByRole("button", { name: "Suggest changes" })).toBeInTheDocument()
    expect(screen.getByRole("group", { name: "Change mode" })).toHaveTextContent("Suggest")
    expect(screen.queryByRole("button", { name: "Edit" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Accept" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Reject" })).not.toBeInTheDocument()
    expect(screen.getByText("Pending owner review.")).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Share" })).not.toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Add repository" })).not.toBeInTheDocument()

    fireEvent.click(screen.getByRole("tab", { name: "Markdown" }))
    fireEvent.change(screen.getByRole("textbox", { name: "Markdown editor" }), { target: { value: "Alpha beta delta" } })
    fireEvent.click(screen.getByRole("button", { name: "Suggest changes" }))

    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/3/suggestions", expect.objectContaining({ method: "POST" })))
    const request = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/3/suggestions" && call[1]?.method === "POST")
    expect(JSON.parse(String(request?.[1]?.body))).toMatchObject({
      suggestion: { original_markdown: "Alpha beta gamma", proposed_markdown: "Alpha beta delta" }
    })
  })

  it("keeps the editor layout responsive with fixed grid constraints", async () => {
    mockFetch()
    const { container } = renderSurface("/design_docs/1")

    await screen.findByRole("textbox", { name: "Rich Text editor" })
    expect(container.querySelector(".min-h-\\[36rem\\]")).not.toBeNull()
    expect(container.querySelector(".xl\\:grid-cols-\\[minmax\\(0\\,1fr\\)_22rem\\]")).not.toBeNull()
    expect(container.querySelector(".lg\\:grid-cols-2")).toBeNull()
  })

  it("autosaves owner draft edits so reload preserves them before checkpoint save", async () => {
    let currentDoc = { ...docDetail }
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1" && (!init || init.method === undefined)) {
        return jsonResponse({ design_doc: currentDoc })
      }
      if (url.pathname === "/api/v1/app/design_docs/1" && init?.method === "PATCH") {
        const payload = JSON.parse(String(init.body))
        currentDoc = {
          ...currentDoc,
          title: payload.design_doc.title,
          markdown: payload.design_doc.markdown,
          rendered_markdown: payload.design_doc.markdown,
          canonical_revision: "revision-2"
        }
        return jsonResponse({ canonical_revision: "revision-2", mode: "canonical", message: "Design doc updated." })
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    const first = renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    fireEvent.change(screen.getByRole("textbox", { name: "Markdown editor" }), { target: { value: "Autosaved owner draft" } })

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1", expect.objectContaining({ method: "PATCH" }))
    })
    const autosaveRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/1" && call[1]?.method === "PATCH")
    expect(JSON.parse(String(autosaveRequest?.[1]?.body))).toMatchObject({
      design_doc: { markdown: "Autosaved owner draft" }
    })
    expect(JSON.parse(String(autosaveRequest?.[1]?.body)).design_doc.checkpoint).toBeUndefined()

    first.unmount()
    renderSurface("/design_docs/1")

    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    expect(screen.getByRole("textbox", { name: "Markdown editor" })).toHaveValue("Autosaved owner draft")
  })

  it("stops retrying a failed autosave until the draft changes and shows the server error", async () => {
    let patchCount = 0
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1" && (!init || init.method === undefined)) {
        return jsonResponse({ design_doc: docDetail })
      }
      if (url.pathname === "/api/v1/app/design_docs/1" && init?.method === "PATCH") {
        patchCount += 1
        return jsonResponse({ error: { code: "validation_failed", message: "Title can't be blank" } }, 422)
      }
      if (url.pathname === "/api/v1/app/design_docs/1/threads/7/resolve" && init?.method === "POST") {
        return jsonResponse({ thread: { ...docDetail.threads[0], state: "resolved" }, message: "Comment thread resolved." })
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const editor = screen.getByRole("textbox", { name: "Markdown editor" })
    vi.useFakeTimers()
    try {
      fireEvent.change(editor, { target: { value: "First rejected draft" } })
      await act(async () => vi.runOnlyPendingTimersAsync())

      expect(screen.getByRole("alert")).toHaveTextContent("Title can't be blank")
      await act(async () => vi.runOnlyPendingTimersAsync())
      expect(patchCount).toBe(1)

      fireEvent.click(screen.getByRole("button", { name: "Accept" }))
      await act(async () => vi.advanceTimersByTimeAsync(0))
      expect(fetchSpy.mock.calls.some((call) => String(call[0]).endsWith("/suggestions/9/accept"))).toBe(false)
      expect(screen.getAllByRole("alert").some((alert) => alert.textContent?.includes("Title can't be blank"))).toBe(true)

      fireEvent.click(screen.getByRole("button", { name: "Resolve" }))
      await act(async () => vi.advanceTimersByTimeAsync(0))
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/1/threads/7/resolve", expect.objectContaining({ method: "POST" }))
      expect(screen.queryByRole("button", { name: "Resolve" })).not.toBeInTheDocument()
      expect(screen.getByRole("alert")).toHaveTextContent("Title can't be blank")
      await act(async () => vi.runOnlyPendingTimersAsync())
      expect(patchCount).toBe(1)

      fireEvent.change(editor, { target: { value: "Second rejected draft" } })
      await act(async () => vi.runOnlyPendingTimersAsync())
      expect(patchCount).toBe(2)
    } finally {
      vi.useRealTimers()
    }
  })

  it("shows the server conflict reason when accepting a stale suggestion", async () => {
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1" && (!init || init.method === undefined)) {
        return jsonResponse({ design_doc: docDetail })
      }
      if (url.pathname === "/api/v1/app/design_docs/1/suggestions/9/accept" && init?.method === "POST") {
        return jsonResponse({ error: { code: "conflict", message: "Original text no longer matches the suggestion anchor." } }, 409)
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    renderSurface("/design_docs/1")
    fireEvent.click(await screen.findByRole("button", { name: "Accept" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Original text no longer matches the suggestion anchor.")
  })

  it("287 and 288 never infer a canonical section from shifted suggestion offsets after autosave", async () => {
    const markdown = "# One\nA\n# Two\nMore details"
    const draft = "Introduction\n" + markdown
    const detail = {
      ...docWithMarkdown(markdown, { permissions: reviewerDocDetail.permissions }),
      sections: [
        { text: "One", level: 1, start_offset: 0, end_offset: 8 },
        { text: "Two", level: 1, start_offset: 8, end_offset: markdown.length }
      ]
    }
    const fetch = mockFetch(detail)
    let readFocus: () => string | undefined
    function Probe() {
      const context = useActionContext()
      readFocus = () => context?.snapshot().focus?.id
      return null
    }
    const client = new QueryClient()
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter initialEntries={["/design_docs/1"]}>
          <ActionScope>
            <Probe />
            <Routes>
              <Route path="/design_docs/:id" element={<DesignDocsTestRoute />} />
            </Routes>
          </ActionScope>
        </MemoryRouter>
      </QueryClientProvider>
    )
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    const editor = screen.getByRole<HTMLTextAreaElement>("textbox", { name: "Markdown editor" })
    editor.setSelectionRange(2, 2)
    fireEvent.keyUp(editor)
    expect(readFocus!()).toBe("1:0")
    const suggestion = { ...docDetail.suggestions[0], proposed_markdown: draft, original_markdown: markdown, thread_id: null }
    fetch.mockResolvedValueOnce(jsonResponse({ canonical_revision: detail.canonical_revision, suggestion }, 201))
    fireEvent.change(editor, { target: { value: draft } })
    await waitFor(() =>
      expect(client.getQueryData(["design_docs", "detail", "1"])).toMatchObject({
        design_doc: { suggestions: [expect.objectContaining({ proposed_markdown: draft })] }
      })
    )
    editor.setSelectionRange(draft.indexOf("One"), draft.indexOf("One") + 3)
    fireEvent.keyUp(editor)
    expect(readFocus!()).toBeUndefined()
    expect(editor).toHaveValue(draft)
  })

  it("autosaves pending suggestions so reload preserves them before owner review", async () => {
    const reviewerDoc = { ...reviewerDocDetail, suggestions: [] as typeof docDetail.suggestions, pending_suggestions_count: 0 }
    let currentDoc = reviewerDoc
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/3" && (!init || init.method === undefined)) {
        return jsonResponse({ design_doc: currentDoc })
      }
      if (url.pathname === "/api/v1/app/design_docs/3/suggestions" && init?.method === "POST") {
        const payload = JSON.parse(String(init.body))
        currentDoc = {
          ...currentDoc,
          suggestions: [
            {
              ...docDetail.suggestions[0],
              id: 40,
              original_markdown: payload.suggestion.original_markdown,
              proposed_markdown: payload.suggestion.proposed_markdown,
              suggested_markdown: payload.suggestion.proposed_markdown,
              render_mode: "block",
              provenance: { autosave: true }
            }
          ],
          pending_suggestions_count: 1
        }
        return jsonResponse({ design_doc: currentDoc, suggestion: currentDoc.suggestions[0], message: "Suggestion created." }, 201)
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    const first = renderSurface("/design_docs/3")
    fireEvent.click(await screen.findByRole("tab", { name: "Markdown" }))
    fireEvent.change(screen.getByRole("textbox", { name: "Markdown editor" }), { target: { value: "Autosaved suggestion draft" } })

    await waitFor(() => {
      expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/design_docs/3/suggestions", expect.objectContaining({ method: "POST" }))
    })
    const autosaveRequest = fetchSpy.mock.calls.find((call) => String(call[0]) === "/api/v1/app/design_docs/3/suggestions" && call[1]?.method === "POST")
    expect(JSON.parse(String(autosaveRequest?.[1]?.body))).toMatchObject({
      suggestion: { proposed_markdown: "Autosaved suggestion draft", autosave: true }
    })

    first.unmount()
    renderSurface("/design_docs/3")

    await waitFor(() => expect(screen.getAllByText("Autosaved suggestion draft").length).toBeGreaterThan(0))
  })

  it("hides a stale-anchored comment from the current thread rail but shows it when viewing the version where it existed", async () => {
    const historicalVersion = {
      id: 1,
      version_number: 1,
      markdown: "Historical body",
      actor_kind: "user",
      actor: docDetail.owner,
      change_summary: "Initial",
      metadata: {},
      created_at: "2026-08-29T12:00:00Z"
    }
    const staleThread = {
      id: 70,
      state: "open" as const,
      anchor: {
        id: 90,
        anchor_key: "stale-a",
        marker_id: "stale-a",
        anchor_kind: "range" as const,
        status: "stale",
        start_offset: 0,
        end_offset: 4,
        last_known_start_offset: 0,
        last_known_end_offset: 4,
        selected_markdown: "Once",
        selected_text: "Once",
        prefix_context: null,
        suffix_context: null
      },
      opened_by: docDetail.owner,
      resolved_by: null,
      resolved_at: null,
      comments: [
        {
          id: 71,
          author_kind: "user",
          author: docDetail.owner,
          body: "This got overwritten",
          created_at: "2026-09-01T00:00:00Z",
          updated_at: "2026-09-01T00:00:00Z"
        }
      ],
      created_at: "2026-09-01T00:00:00Z",
      updated_at: "2026-09-01T00:00:00Z"
    }
    const docWithStaleThread = { ...docDetail, threads: [...docDetail.threads, staleThread] }
    vi.spyOn(window, "fetch").mockImplementation(async (input, init) => {
      const url = new URL(String(input), "http://test.host")
      if (url.pathname === "/api/v1/app/repositories") {
        return jsonResponse({ active_repositories: [{ id: 10, slug: "acme/widgets" }], archived_repositories: [], new_repository_path: "/repositories/new" })
      }
      if (url.pathname === "/api/v1/app/design_docs/1" && (!init || init.method === undefined)) {
        return jsonResponse({ design_doc: docWithStaleThread })
      }
      if (url.pathname === "/api/v1/app/design_docs/1/versions") {
        return jsonResponse({ design_doc: docWithStaleThread, versions: [historicalVersion] })
      }
      if (url.pathname === "/api/v1/app/design_docs/1/versions/1/threads") {
        return jsonResponse({ design_doc: docWithStaleThread, version: historicalVersion, threads: [staleThread], suggestions: [] })
      }
      return jsonResponse({ error: { message: `Unhandled ${url.pathname}` } }, 404)
    })

    renderSurface("/design_docs/1")

    await screen.findByText("Needs evidence")
    expect(screen.queryByText("This got overwritten")).not.toBeInTheDocument()

    const versionSelect = screen.getByRole("combobox", { name: "Version selection" })
    fireEvent.focus(versionSelect)
    await screen.findByRole("option", { name: "v1 - Initial" })
    fireEvent.change(versionSelect, { target: { value: "1" } })

    expect(await screen.findByText("This got overwritten")).toBeInTheDocument()
    expect(await screen.findByText(/Viewing comments and suggestions as of v1\b/)).toBeInTheDocument()
    expect(screen.queryByRole("button", { name: "Resolve" })).not.toBeInTheDocument()
  })
})
