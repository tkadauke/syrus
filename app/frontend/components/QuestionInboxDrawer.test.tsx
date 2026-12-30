import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import { MemoryRouter } from "react-router-dom"
import { afterEach, describe, expect, it, vi } from "vitest"
import i18n from "../i18n"
import { resetEntityStoreForTest, upsertEntity } from "../lib/entityStore"
import { jsonResponse } from "../testSupport"
import { QuestionInboxDrawer, QuestionsActivityPanel } from "./QuestionInboxDrawer"

describe("QuestionInboxDrawer", () => {
  afterEach(() => {
    resetEntityStoreForTest()
    vi.restoreAllMocks()
    vi.unstubAllGlobals()
  })

  it.each(["drawer", "activity"])("keeps context, previews and independent drafts in the %s", async (surface) => {
    const makeQuestion = (id: number) => ({
      id,
      job_id: id,
      job_slug: `JOB-${id}`,
      job_title: `Title ${id}`,
      job_path: `/jobs/${id}`,
      repository_slug: `owner/repo-${id}`,
      repository_path: `/repositories/${id + 10}`,
      epic: id === 1 ? { number: 7, slug: "EPIC-7", title: "Parent", path: "/epics/97" } : null,
      questions: [{ question: "Choose", options: ["One", "Two"], multiple: id === 2 }]
    })
    let waiting = [makeQuestion(1), makeQuestion(2)]
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation(async (input) => {
      if (String(input) === "/api/v1/app/agent_questions") return jsonResponse({ questions: waiting })
      if (String(input) === "/api/v1/app/epics/EPIC-7/preview")
        return jsonResponse({ epic: { display_number: "EPIC-7", state: "open", title: "Epic preview" }, jobs: [] })
      return jsonResponse({ job: { id: 1, state: "open", issue_title: "Job preview", issue_body: "**Details**" } })
    })
    const writeText = vi.fn().mockResolvedValue(undefined)
    vi.stubGlobal("navigator", { clipboard: { writeText } })
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const navigate = vi.fn()
    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          {surface === "drawer" ? (
            <QuestionInboxDrawer prefix="/app-shell" onNavigate={navigate} />
          ) : (
            <QuestionsActivityPanel prefix="/app-shell" navigateTo={navigate} />
          )}
        </MemoryRouter>
      </QueryClientProvider>
    )
    if (surface === "drawer") fireEvent.click(await screen.findByRole("button", { name: "Open questions: 2" }))
    const [first, second] = (await screen.findAllByRole("article")).map((item) => within(item))
    const repo = first.getByRole("link", { name: "owner/repo-1" })
    expect(repo).toHaveAttribute("href", "/app-shell/repositories/11")
    expect(second.getByRole("link", { name: "owner/repo-2" })).toHaveAttribute("href", "/app-shell/repositories/12")
    expect(second.getByRole("link", { name: "Title 2" })).toHaveAttribute("href", "/app-shell/jobs/2")
    expect(second.queryByText("Parent")).toBeNull()
    expect(first.getByText("Parent")).toBeVisible()
    // Observe native link handling before suppressing jsdom's unsupported document navigation.
    const nativeClick = vi.fn((event: MouseEvent) => {
      const handled = event.defaultPrevented
      event.preventDefault()
      return handled
    })
    document.addEventListener("click", nativeClick, { once: true })
    fireEvent.click(repo, { ctrlKey: true })
    expect(nativeClick).toHaveReturnedWith(false)
    fireEvent.change(first.getByRole("textbox"), { target: { value: "Draft" } })
    fireEvent.click(second.getByRole("checkbox", { name: "Toggle One" }))
    for (const slug of ["EPIC-7", "JOB-1"]) {
      fireEvent.click(first.getByRole("button", { name: `Copy ${slug} to clipboard` }))
      expect(writeText).toHaveBeenLastCalledWith(slug)
    }
    const jobReads = () => fetchSpy.mock.calls.map(([url]) => String(url)).filter((url) => url.startsWith("/api/v1/app/jobs/"))
    expect(jobReads()).toEqual([])
    const show = "Show job description"
    const hide = "Hide job description"
    expect(first.getByRole("button", { name: show })).toHaveAttribute("aria-expanded", "false")
    fireEvent.click(first.getByRole("button", { name: show }))
    expect((await first.findByText("Details")).tagName).toBe("STRONG")
    fireEvent.click(first.getByRole("button", { name: hide }))
    fireEvent.click(first.getByRole("button", { name: show }))
    expect(jobReads()).toEqual(["/api/v1/app/jobs/1"])
    upsertEntity({ kind: "jobs", id: 2, fields: { issue_body: null }, completeness: "detail", source: "test" })
    fireEvent.click(second.getByRole("button", { name: show }))
    expect(second.getByText("No job description provided.")).toBeVisible()
    expect(jobReads()).toEqual(["/api/v1/app/jobs/1"])
    fireEvent.click(second.getByRole("button", { name: hide }))
    waiting = [makeQuestion(2), { ...makeQuestion(1), job_title: "Renamed" }]
    await client.refetchQueries({ queryKey: ["agent-questions"] })
    expect(await first.findByText("Renamed")).toBeVisible()
    expect(first.getByRole("textbox")).toHaveValue("Draft")
    expect(second.getByRole("checkbox", { name: "Toggle One" })).toBeChecked()
    expect(first.getByRole("button", { name: hide })).toHaveAttribute("aria-expanded", "true")
    expect(second.getByRole("button", { name: show })).toHaveAttribute("aria-expanded", "false")
    const epic = first.getByRole("button", { name: "Preview EPIC-7" })
    fireEvent.click(epic)
    expect(await screen.findByText("Epic preview")).toBeVisible()
    fireEvent.keyDown(document, { key: "Escape" })
    fireEvent.keyDown(epic, { key: "Enter" })
    expect(await screen.findByRole("link", { name: "Open EPIC-7" })).toHaveAttribute("href", "/app-shell/epics/97")
    fireEvent.keyDown(document, { key: "Escape" })
    fireEvent.focus(first.getByRole("button", { name: "Preview JOB-1" }))
    expect(await screen.findByText("Job preview")).toBeVisible()
    expect(navigate).not.toHaveBeenCalled()
    expect(fetchSpy.mock.calls.some(([, init]) => init?.method === "POST")).toBe(false)
    fireEvent.click(repo)
    expect(navigate).toHaveBeenCalledTimes(1)
    if (surface === "activity") expect(navigate).toHaveBeenCalledWith("/app-shell/repositories/11")
  })

  it("leaves answers enabled while a description loads or fails", async () => {
    let resolveDetail!: (response: Response) => void
    const detail = new Promise<Response>((resolve) => {
      resolveDetail = resolve
    })
    vi.spyOn(window, "fetch")
      .mockResolvedValueOnce(
        jsonResponse({
          questions: [
            {
              id: 3,
              job_id: 5,
              job_slug: "JOB-5",
              job_title: "Plan",
              job_path: "/jobs/5",
              repository_slug: "owner/project",
              repository_path: "/repositories/4",
              questions: [{ question: "Why?" }]
            }
          ]
        })
      )
      .mockReturnValue(detail)
    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter>
          <QuestionsActivityPanel prefix="" navigateTo={vi.fn()} />
        </MemoryRouter>
      </QueryClientProvider>
    )
    fireEvent.click(await screen.findByRole("button", { name: "Show job description" }))
    expect(screen.getByText("Loading job description…")).toBeVisible()
    fireEvent.change(screen.getByRole("textbox"), { target: { value: "Because" } })
    resolveDetail(jsonResponse({}, 500))
    expect(await screen.findByText("Could not load the job description.")).toBeVisible()
    expect(screen.getByRole("button", { name: "Submit" })).toBeEnabled()
  })

  it("pluralizes the arrival announcement in every locale", async () => {
    try {
      expect(i18n.t("nav:question_inbox.arrived", { count: 1 })).toBe("1 new question arrived.")
      expect(i18n.t("nav:question_inbox.arrived", { count: 3 })).toBe("3 new questions arrived.")
      await i18n.changeLanguage("de")
      expect(i18n.t("nav:question_inbox.arrived", { count: 3 })).toBe("3 neue Fragen sind eingetroffen.")
      await i18n.changeLanguage("la")
      expect(i18n.t("nav:question_inbox.arrived", { count: 3 })).toBe("3 novae quaestiones advenerunt.")
    } finally {
      await i18n.changeLanguage("en")
    }
  })

  it("supports callers whose existing API fixture omits question data", async () => {
    vi.spyOn(window, "fetch").mockResolvedValue(new Response(JSON.stringify({}), { status: 200, headers: { "Content-Type": "application/json" } }))

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter>
          <QuestionInboxDrawer />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const trigger = await screen.findByRole("button", { name: "Open questions: 0" })
    fireEvent.click(trigger)
    expect(await screen.findByText("No questions are waiting for an answer.")).toBeInTheDocument()
  })

  it("treats questions already waiting at first load as the baseline, and announces only later arrivals", async () => {
    const question = (id: number) => ({
      id,
      job_id: id,
      job_slug: `JOB-${id}`,
      job_title: `Question ${id}`,
      repository_slug: "acme/widgets",
      asked_at: "2026-01-01T00:00:00Z",
      times_out_at: null,
      questions: [{ question: "Which path?", options: ["Fast", "Careful"], multiple: false }],
      app_answer_path: `/api/v1/app/agent_questions/${id}/answer`,
      job_path: `/jobs/${id}`
    })
    let waiting = [question(1), question(2)]
    vi.spyOn(window, "fetch").mockImplementation(() =>
      Promise.resolve(new Response(JSON.stringify({ questions: waiting }), { status: 200, headers: { "Content-Type": "application/json" } }))
    )
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })

    render(
      <QueryClientProvider client={client}>
        <MemoryRouter>
          <QuestionInboxDrawer />
        </MemoryRouter>
      </QueryClientProvider>
    )

    expect(await screen.findByRole("button", { name: "Open questions: 2" })).toBeInTheDocument()
    expect(screen.queryByRole("status")).not.toBeInTheDocument()

    waiting = [question(1), question(2), question(3)]
    await client.refetchQueries({ queryKey: ["agent-questions", "open"] })

    expect(await screen.findByRole("button", { name: "Open questions: 3" })).toBeInTheDocument()
    expect(await screen.findByRole("status")).toHaveTextContent("1 new question arrived.")
  })

  it("shows the open count and answers with the shared question component", async () => {
    const fetchSpy = vi.spyOn(window, "fetch").mockImplementation((input, init) => {
      const path = String(input)
      if (path === "/api/v1/app/agent_questions/7/answer" && init?.method === "POST") {
        return Promise.resolve(new Response(JSON.stringify({ message: "Answer submitted." }), { status: 200, headers: { "Content-Type": "application/json" } }))
      }
      return Promise.resolve(
        new Response(
          JSON.stringify({
            questions: [
              {
                id: 7,
                job_id: 3,
                job_slug: "JOB-3",
                job_title: "Clarify behavior",
                repository_path: "/repositories/42",
                epic: null,
                repository_slug: "acme/widgets",
                asked_at: "2026-01-01T00:00:00Z",
                times_out_at: null,
                questions: [{ question: "Which path?", options: ["Fast", "Careful"], multiple: false }],
                app_answer_path: "/api/v1/app/agent_questions/7/answer",
                job_path: "/jobs/3"
              }
            ]
          }),
          { status: 200, headers: { "Content-Type": "application/json" } }
        )
      )
    })

    render(
      <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
        <MemoryRouter>
          <QuestionInboxDrawer />
        </MemoryRouter>
      </QueryClientProvider>
    )

    const trigger = await screen.findByRole("button", { name: "Open questions: 1" })
    fireEvent.click(trigger)
    expect(screen.getByRole("link", { name: "Clarify behavior" })).toHaveAttribute("href", "/jobs/3")
    fireEvent.click(screen.getByRole("button", { name: "Careful" }))
    await waitFor(() => expect(fetchSpy).toHaveBeenCalledWith("/api/v1/app/agent_questions/7/answer", expect.objectContaining({ method: "POST" })))
  })
})
