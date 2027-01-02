import { postJson } from "../../api/client"
import { searchChatProposals } from "../../api/chats"
import { encodeFilterTree } from "../../components/filterBar/helpers"
import type { Choice, Provider } from "../types"
import { cancelled, command, handoff, label } from "../workspace/owner"
import { shell } from "../workspace/shell"
import { SearchForm, type Search } from "../workspace/SearchForm"

type Hits = { results: { path: string; line: number; text: string }[]; incomplete: boolean; coverage: { skipped_large_files: number } }
type Docs = { results: { title: string; heading: string; snippet: string }[] }

export default {
  // Outside the signed-in workspace there are no handoffs to discover.
  get source() {
    return shell.mounted() ? ("server" as const) : ("browser" as const)
  },
  commands(context) {
    const ui = shell.get(context)
    if (!ui) return []
    const { account } = context
    function form(key: string, search: Search, scope?: string) {
      const title = [label(key), scope].filter(Boolean).join(" · ")
      ui!.show((close) => <SearchForm title={title} search={search} code={key === "code"} close={close} />)
      return handoff
    }
    const rows = [
      command(704, "chats", "search", "chat", "form", () =>
        form("chats", async (query) => {
          ui.navigate("/chats/search?" + new URLSearchParams({ q: query }))
        })
      ),
      command(705, "jobs", "search", "job", "form", () =>
        form("jobs", async (query) => {
          ui.navigate("/dashboard/jobs?q=" + encodeFilterTree({ and: [{ field: "search", op: "contains", value: query }] }))
        })
      ),
      command(706, "docs", "search", "doc", "form", () =>
        form("docs", async (query, _, signal) => {
          const { results } = await postJson<Docs>("/api/v1/app/workspace_search/docs", { account, query }, signal)
          return { rows: results.map((row) => ({ title: row.title + " · " + row.heading, text: row.snippet })) }
        })
      )
    ]
    function scoped(id: number, key: string, currentKey: string, search: (choice: Choice) => Search) {
      rows.push(
        command(
          id,
          key,
          "search",
          "search",
          "form",
          ({ targets }) => {
            const choice = targets[0] as Choice
            return form(key, search(choice), choice.label)
          },
          { target: "explicit" }
        )
      )
      rows.push(
        command(
          id,
          currentKey,
          "search",
          "search",
          "form",
          async ({ signal }) => {
            const { route, selection } = context
            const response = await postJson<{ rows: Choice[]; failed: boolean }>(
              "/api/v1/app/actions/lookup",
              { provider: "core.scopedSearch", account, route, selection, command: currentKey, query: "" },
              signal
            )
            const [choice] = response.rows
            if (
              signal.aborted ||
              response.failed ||
              response.rows.length !== 1 ||
              choice.id !== /^\/(?:app-shell\/)?(?:repositories|chats)\/([1-9]\d*)(?:\/|$)/.exec(route)?.[1]
            )
              return cancelled()
            return form(key, search(choice), choice.label)
          },
          { label: label(key) }
        )
      )
    }
    scoped(703, "code", "currentCode", (repo) => async (query, path, signal) => {
      const data = await postJson<Hits>("/api/v1/app/workspace_search/code", { account, repository_id: repo.id, slug: repo.revision, query, path }, signal)
      return {
        incomplete: data.incomplete || data.coverage.skipped_large_files > 0,
        rows: data.results.map((hit) => ({ title: hit.path + ":" + hit.line, text: hit.text }))
      }
    })
    scoped(708, "proposals", "currentProposals", (chat) => async (query, _, signal) => {
      const results = await searchChatProposals(chat.id, query, undefined, { signal, action: { account, revision: chat.revision } })
      return { rows: results.map((row) => ({ title: row.title, text: row.slug })) }
    })
    return rows
  }
} satisfies Provider
