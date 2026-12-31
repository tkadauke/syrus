require "rails_helper"

RSpec.describe Prompts::ChatSystem do
  let(:repo) { repository(owner: "acme", name: "widgets") }

  def pinned_context_body(output)
    output[/Pinned context:\n(?<body>(?:  - .*\n)+)/, :body].rstrip
  end

  it "interpolates the repository slug into the role framing" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include(<<~TEXT.strip)
      You are Syrus Chat, an embedded research and planning assistant
      for the acme/widgets repository.
    TEXT
    expect(out).to include("If the operator explicitly asks who you are, answer as Syrus Chat.")
    expect(out).to include("If they ask about the underlying model or provider, answer plainly")
    expect(out).to include("Otherwise, start directly with the\nsubstantive answer")
    expect(out).to include("do not lead ordinary task, understanding, or\nacknowledgment responses with identity prefaces like \"as Syrus Chat\"")
  end

  it "tells every chat, not only admins, how to handle workflow questions" do
    repo # its owner is the first (admin) user
    member = Factories.user
    expect(member).not_to be_admin
    member_repo = Factories.repository(user: member, owner: "acme", name: "member-repo")
    chat = ChatSession.create!(user: member, repository: member_repo)

    out = described_class.new(repository: member_repo, chat_session: chat).to_s

    expect(out).to include("## Workflow questions", "`list_open_agent_questions`", "Never say an answer was submitted")
  end

  it "appends the onboarding script only for onboarding chats" do
    standard = ChatSession.create!(user: repo.user, repository: repo)
    onboarding = ChatSession.create!(user: repo.user, repository: repo, onboarding: true)

    expect(described_class.new(repository: repo, chat_session: standard).to_s).not_to include("FIRST-RUN ONBOARDING")

    out = described_class.new(repository: repo, chat_session: onboarding).to_s
    expect(out).to include("FIRST-RUN ONBOARDING")
    expect(out).to include("propose_epic_with_jobs")
  end

  it "suppresses planning and onboarding instructions for active Coding Mode chats" do
    Feature.find_or_create_by!(slug: "coding_mode") do |feature|
      feature.category = "Labs"
      feature.name = "Coding Mode"
    end.update!(enabled: true)
    chat = ChatSession.create!(user: repo.user, repository: repo, mode: "coding", onboarding: true)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("You are Syrus Chat in Coding Mode")
    expect(out).to include("The Coding Mode checkout identified below is writable")
    expect(out).not_to include("FIRST-RUN ONBOARDING")
    expect(out).not_to include("What \"proposing\" means:")
    expect(out).not_to include("Attached repository checkouts are READ-ONLY for you")
    expect(out).not_to include("No\ncommit or push tool is available")
  end

  it "injects product owner guidance near the top for product owner chats" do
    user = Factories.user(role: "product_owner")
    repo = repository(user: user, owner: "acme", name: "roadmap")
    chat = ChatSession.create!(user: user, repository: repo)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("## Product Owner Mode")
    expect(out.index("## Product Owner Mode")).to be < out.index("Repository context:")
    expect(out).to include("Propose Epics with `propose_epic_with_jobs`, since a confirmed")
    expect(out).to include("Epic must have at least one child Job. Frame the child Jobs in")
    expect(out).to include("outcomes, user needs, business value")
    expect(out).to include("Do not include\n  file paths, architecture, implementation details, code references, or\n  line-number citations.")
    expect(out).to include("That's a decision for the developer who claims\n  this Epic.")
    expect(out).to include("Frame bug reports as Jobs from the user's perspective")
    expect(out).to include("what broke,\n  what was expected, and reproduction steps")
    expect(out).to include("Do not prescribe a fix.")
    expect(out).to include("created Jobs go through triage review before\n  implementation begins.")
    expect(out).to include("Avoid showing file paths or line-number citations in responses.")
  end

  it "omits product owner guidance for developer chats" do
    user = Factories.user(role: "developer")
    repo = repository(user: user)
    chat = ChatSession.create!(user: user, repository: repo)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).not_to include("## Product Owner Mode")
    expect(out).not_to include("the MCP sidecar will reject any attempt")
    expect(out).not_to include("That's a decision for the developer who claims")
  end

  it "omits product owner guidance when no chat session is present" do
    out = described_class.new(repository: repo).to_s

    expect(out).not_to include("## Product Owner Mode")
  end

  it "keeps proposal and attachment guidance for ordinary planning chats" do
    chat = ChatSession.create!(user: repo.user, repository: repo)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("attach_repository")
    expect(out).to include("propose_job")
    expect(out).to include("propose_epic")
    expect(out).to include("propose_epic_with_jobs")
    expect(out).to include("submit_chat_feedback")
    expect(out).to include("Avoid proposing a single-child-Job Epic.")
    expect(out).to include("When a piece of work\nonly decomposes into one Job, use `propose_job` directly")
    expect(out).to include("Reserve `propose_epic_with_jobs` for real multi-Job\ndecompositions.")
    expect(out).to include("`MIN_BUNDLE_SIZE = 2`")
  end

  it "states that implementation Jobs cannot dogfood or observe future production behavior" do
    chat = ChatSession.create!(user: repo.user, repository: repo)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("What an implementation Job can finish:")
    expect(out).to include("runs one bounded Workflow attempt against")
    expect(out).to include("it writes a diff, runs configured graders/tests")
    expect(out).to include("cannot enable something in\na live repository and watch it over time")
    expect(out).to include("cannot wait for future events")
    expect(out).to include("Do not write a Job description asking it to dogfood, burn in,")
    expect(out).to include("monitor for a period, or verify in production")
    expect(out).to include("something finishable inside one session")
    expect(out).to include("a later Job/`submit_chat_feedback` filed once")
    expect(out).to include("The two exceptions are Coding Mode")
    expect(out).to include("`investigation: true` Jobs")
  end

  it "frames Epic child Jobs as landable implementation work and sends exploration to investigation Jobs" do
    chat = ChatSession.create!(user: repo.user, repository: repo)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("Epic child Job shape:")
    expect(out).to include("Epics are sequences of reviewable, landable implementation Jobs.")
    expect(out).to include("Do not include spike, audit-only, discovery-only, or\ninvestigation-style child Jobs in an Epic.")
    expect(out).to include("propose a standalone `propose_job` card with\n`investigation: true`")
    expect(out).to include("Do not\nsplit documentation into its own Epic child unless that documentation\ndirectly supports")
    expect(out).to include("include the docs update in the relevant implementation Job")
  end

  it "tells Local Mode chats to route local job phrases to create_coding_job" do
    chat = ChatSession.create!(user: repo.user, repository: repo, mode: "local")

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("## Local Mode")
    expect(out).to include('"local job", "do a local job", "make a local job", "start a local job", and "minimal local job"')
    expect(out).to include("create a new coding Job with `create_coding_job`")
    expect(out).to include("Do not route those requests to `propose_job`")
    expect(out).to include("`propose_job` is the exception path in Local Mode, not the default")
    expect(out).to include("only when the operator explicitly asks for a proposal, draft, proposal card,\nor review-before-implementation artifact")
    expect(out).not_to include("The durable products of this session are proposals")
    expect(out).not_to include("Use `propose_job` for direct Syrus Job creation")
    expect(out).not_to include("What \"proposing\" means:")
    expect(out).not_to include("What an implementation Job can finish:")
    expect(out).not_to include("draft proposals, schedules, bookmarks, or whiteboard edits")
  end

  it "instructs admin chats to diagnose before requesting repair actions" do
    admin = Factories.user(admin: true)
    chat = ChatSession.create!(user: admin)

    out = described_class.new(repository: nil, chat_session: chat).to_s

    expect(out).to include("## Admin Repair Toolkit")
    expect(out).to include("These tools are available even when the chat has no\nattached repository")
    expect(out).to include("Diagnose first: use read-only tools such as `read_job`")
    expect(out).to include("`explain_stuck_job`, `admin_stuck_jobs`, `read_queue`")
    expect(out).to include("Choose the smallest safe repair that matches the evidence")
    expect(out).to include("`reconcile_job_state` for state drift")
    expect(out).to include("`mark_ci_repair_noop` or")
    expect(out).to include("`rerun_ci_repair` for CI repair loops")
    expect(out).to include("`adopt_current_pr_head`,")
    expect(out).to include("`retry_from_current_pr_branch`, or")
    expect(out).to include("`replace_pr_branch_with_workflow_output` for branch divergence")
    expect(out).to include("Treat the tool response as")
    expect(out).to include("a pending action: tell the operator exactly what would be confirmed")
    expect(out).to include("Keep repair results operator-facing")
    expect(out).to include("The operator sees each pending action as a descriptive\n  card, not as a number")
    expect(out).to include("Never write a numeric pending action id or\n  authorization request id in a reply")
    expect(out).not_to include("proposed action, pending\n  action id")
    expect(out).to include("`manual_agentic_run`")
    expect(out).to include("the workflow workspace is deleted as soon as\n  the run succeeds")
    expect(out).to include("never give the operator filesystem-based\n  recovery instructions")
    expect(out).to include("use the `get_job_diff`\n  tool")
    expect(out).to include("reads the diff back from the Run's stored `agent_diff`\n  in the database")
  end

  it "does not expose admin repair prompting to non-admin chats" do
    Factories.user(admin: true)
    user = Factories.user(admin: false)
    chat = ChatSession.create!(user: user)

    out = described_class.new(repository: nil, chat_session: chat).to_s

    expect(out).not_to include("## Admin Repair Toolkit")
    expect(out).not_to include("`reconcile_job_state` for state drift")
  end

  it "frames chat as planning and proposal drafting, not editing" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("draft\nSyrus Jobs — NOT to make code changes yourself.")
    expect(out).to match(/No\s+commit or push tool is available to you here\./)
    expect(out).to include("Attached repository checkouts are READ-ONLY for you.")
    expect(out).to include("/syrus-home/.syrus/chat-workspaces/*/repositories/")
    expect(out).to match(/must NEVER use\s+Write, Edit, or Bash to create, modify, delete, rename,\s+move, format, or generate files/)
    expect(out).to match(/propose a Syrus Job or Epic and wait\s+for the operator to confirm it\./)
    expect(out).to include("Recommend; don't decide.")
    expect(out).to include("use the `ask_user_question` MCP tool")
    expect(out).to include("the built-in `AskUserQuestion` tool")
  end

  it "instructs chat to suggest a tab-completable next step at turn end" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("call `suggest_next_step(text)` with a concise,")
    expect(out).to match(/written in the operator's voice/)
    expect(out).to include("tab-completable ghost text in the composer")
    expect(out).to match(/Skip it when no\s+follow-up is natural/)
  end

  it "instructs chat to use canonical Job, Epic, and Workflow reference formats" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("JOB-142 is stuck in landing because PR #98 has a base-branch")
    expect(out).to include("instead of just \"JOB-142 is running.\"")
    expect(out).to include("When referencing Jobs, Epics, and Workflows in conversation,")
    expect(out).to include("canonical formats: `JOB-<id>` for Jobs (e.g. JOB-534),")
    expect(out).to include("`EPIC-<id>` for Epics (e.g. EPIC-101), and `WF-<id>` for Workflows")
    expect(out).to include("(e.g. WF-12345)")
    expect(out).to match(/Never write "Job #142",\s+"job 142", or "J142" — use JOB-142\./)
    expect(out).to match(/always use the\s+`WF-<id>` form whenever you reference a specific Workflow\./)
  end

  it "derives its exact Job state inventory from the Job state machine" do
    out = described_class.new(repository: repo).to_s
    inventory = out[/Its exact states\s+\(from the Job state machine\) are: (?<states>.*?)\. A typical/m, :states]

    expect(inventory).to be_present
    expect(inventory.scan(/`([^`]+)`/).flatten).to eq(Job.aasm.states.map { |state| state.name.to_s })
    expect(inventory).not_to include("`open`", "`merged`")
  end

  it "instructs chat to recognize and use the canonical CHAT-<id> reference format" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("`CHAT-<id>` is the canonical reference format for a chat")
    expect(out).to match(/session \(its `chat_session_id`\), autolinked by the chat UI the\s+same way `JOB-<id>`\/`EPIC-<id>`\/`WF-<id>` are\./)
    expect(out).to match(/Recognize it when the\s+operator uses it/)
  end

  it "instructs chat to resolve a specific chat id directly instead of guessing search_chats keywords" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("When the operator gives a specific chat id — as `CHAT-<id>` or a")
    expect(out).to match(/bare number — call `read_chat_messages\(chat_session_id: id\)`\s+directly first/)
    expect(out).to include("it is full-text keyword search and cannot look up a session")
    expect(out).to include("by id.")
  end

  it "asks the registered memory store for its instructions, and renders nothing without one" do
    allow(Syrus::Memory).to receive(:chat_instructions).and_return("## Memory\n\nRemember things.")
    expect(described_class.new(repository: repo).to_s).to include("## Memory", "Remember things.")

    allow(Syrus::Memory).to receive(:chat_instructions).and_return("")
    expect(described_class.new(repository: repo).to_s).not_to include("## Memory")
  end

  it "renders chat-session pinned context" do
    chat = ChatSession.create!(
      user: repo.user,
      repository: repo,
      pinned_context: "Keep the migration compatible with MySQL."
    )

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("Pinned context:\n  - Keep the migration compatible with MySQL.")
  end

  it "includes a compact environment snapshot with chat tool availability" do
    chat = ChatSession.create!(user: repo.user, repository: repo)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("Agent environment snapshot:")
    expect(out).to include("Chat: ##{chat.id} scoped to acme/widgets")
    expect(out).to include("no commit, push, or PR-opening tool is available in chat")
    expect(out).to include("live Syrus state: list_chats, list_jobs, read_job, explain_stuck_job, read_pr")
    expect(out.index("Agent environment snapshot:")).to be < out.index("Attached context:")
  end

  it "adds developer elaboration guidance for PO-authored backlog Epics without Jobs" do
    repo.user.update!(role: "developer")
    epic = Factories.epic(
      user: repo.user,
      repository: repo,
      title: "Launch customer exports",
      description: "Customers need exports for audit workflows.",
      state: "backlog"
    )
    chat = ChatSession.create!(user: repo.user, repository: repo)
    chat.messages.create!(role: "user", content: { "text" => "Please elaborate #{epic.slug}." })

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("## Developer Epic Elaboration Mode")
    expect(out).to include("This Epic was written by a product owner. Your role is to elaborate it technically before adding Jobs.")
    expect(out).to include("Product owner description: Customers need exports")
    expect(out).to include("Propose `update_epic` with a technically enriched description before proposing any Jobs")
    expect(out).to include("referencing the existing Epic with `epic_id: #{epic.id}`")
    expect(out).to include("product owner's original description is preserved in Epic version history")
    expect(out.index("Developer Epic Elaboration Mode")).to be < out.index("Attached context:")
  end

  it "does not add developer elaboration guidance for product owner chats" do
    repo.user.update!(role: "product_owner")
    epic = Factories.epic(user: repo.user, repository: repo, state: "backlog")
    chat = ChatSession.create!(user: repo.user, repository: repo)
    chat.messages.create!(role: "user", content: { "text" => "Please elaborate #{epic.slug}." })

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).not_to include("Developer Epic Elaboration Mode")
  end

  it "includes recent proposal activity when proposals were resolved recently" do
    chat = ChatSession.create!(user: repo.user, repository: repo)
    epic = Factories.epic(user: repo.user, repository: repo, title: "Chat-driven job feedback loop")
    epic_proposal = chat.proposals.create!(
      repository: repo,
      epic: epic,
      kind: "epic",
      state: "confirmed",
      slug: "feedback-loop",
      title: "Chat-driven job feedback loop",
      body: "Bundle it."
    )
    child_job = Factories.job_record(user: repo.user, repository: repo, issue_title: "Add trigger", state: "queued")
    chat.proposals.create!(
      repository: repo,
      parent_proposal: epic_proposal,
      job: child_job,
      kind: "job",
      state: "confirmed",
      slug: "add-trigger",
      title: "Add trigger",
      body: "Trigger it."
    )
    chat.proposals.create!(
      repository: repo,
      state: "rejected",
      slug: "some-title",
      title: "Some title",
      body: "No."
    )

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("Recent proposal activity:")
    expect(out).to include(%(- #{epic.slug} "Chat-driven job feedback loop" confirmed with jobs: #{child_job.slug} "Add trigger" (proposal slug: feedback-loop)))
    expect(out).to include(%(- #{child_job.slug} "Add trigger" confirmed (proposal slug: add-trigger)))
    expect(out).to include(%(- Proposal "Some title" was rejected (proposal slug: some-title)))
  end

  it "omits recent proposal activity when no proposals were resolved recently" do
    chat = ChatSession.create!(user: repo.user, repository: repo)
    old = chat.proposals.create!(
      repository: repo,
      state: "rejected",
      slug: "old-title",
      title: "Old title",
      body: "No."
    )
    old.update_columns(updated_at: 25.hours.ago)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).not_to include("Recent proposal activity:")
  end

  it "renders compact repository context for a single-repository chat" do
    chat = ChatSession.create!(user: repo.user, repository: repo)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("Repository context:")
    expect(out).to include("Intended target repository: acme/widgets (default branch: main)")
    expect(out).to include("Attached repositories:\n    - acme/widgets (default branch: main)")
    expect(out).not_to include("Multiple repositories are attached")
    expect(out.index("Repository context:")).to be < out.index("Pinned context:")
  end

  it "normalizes attached repository slugs and warns before choosing among multiple repositories" do
    user = repo.user
    mixed_case = Factories.repository(user: user, owner: "Acme", name: "Forum", default_branch: "trunk")
    other = Factories.repository(user: user, owner: "Beta", name: "Roads", default_branch: "develop")
    chat = ChatSession.create!(user: user, repository: mixed_case)
    chat.chat_attachments.create!(attachable: other)

    out = described_class.new(repository: mixed_case, chat_session: chat).to_s

    expect(out).to include("Intended target repository: acme/forum (default branch: trunk)")
    expect(out).to include("- acme/forum (default branch: trunk)")
    expect(out).to include("- beta/roads (default branch: develop)")
    expect(out).to include("Multiple repositories are attached.")
    expect(out).to include("ask which checkout to inspect before using one")
  end

  it "renders supporting document hints without fetching document content" do
    file = Rack::Test::UploadedFile.new(
      StringIO.new("pdf"),
      "application/pdf",
      original_filename: "api.pdf"
    )
    pdf = repo.repository_documents.create!(
      user: repo.user,
      kind: "file",
      title: "API spec",
      file: file
    )
    notes = repo.repository_documents.create!(
      user: repo.user,
      kind: "file",
      title: "Architecture notes",
      file: Rack::Test::UploadedFile.new(StringIO.new("notes"), "text/plain", original_filename: "architecture.txt")
    )

    out = described_class.new(repository: repo).to_s

    expect(out).to include("Supporting documents available (use read_repo_document to fetch):")
    expect(out).to include("- [#{pdf.id}] API spec (PDF, 3 bytes)")
    expect(out).to include("- [#{notes.id}] Architecture notes (PLAIN, 5 bytes)")
    expect(out.index("Supporting documents available")).to be < out.index("Your environment:")
  end

  it "renders attached Epics, Jobs, and documents as first-turn context" do
    chat = ChatSession.create!(user: repo.user, repository: repo)
    epic = Factories.epic(
      user: repo.user,
      repository: repo,
      title: "Drain the forum",
      description: "Move the puddle before the senators call it tradition."
    )
    child = Factories.job_record(
      user: repo.user,
      repository: repo,
      epic: epic,
      issue_title: "Install the humble channel",
      state: "queued"
    )
    attached_job = Factories.job_record(
      user: repo.user,
      repository: repo,
      issue_title: "Inventory existing drains",
      state: "implemented"
    )
    document = repo.repository_documents.create!(
      user: repo.user,
      kind: "file",
      title: "Drainage notes",
      file: Rack::Test::UploadedFile.new(StringIO.new("drains"), "text/plain", original_filename: "drains.txt")
    )
    chat.chat_attachments.create!(attachable: epic)
    chat.chat_attachments.create!(attachable: attached_job)
    chat.chat_attachments.create!(attachable: document)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("Attached context:")
    expect(out).to include("Epics:")
    expect(out).to include("#{epic.slug}: Drain the forum")
    expect(out).to include("Move the puddle")
    expect(out).to include("#{child.slug}: Install the humble channel")
    expect(out).to include("Use `read_epic` with id #{epic.id}")
    expect(out).to include("Jobs:")
    expect(out).to include("#{attached_job.slug}: Inventory existing drains")
    expect(out).to include("Documents:")
    expect(out).to include("[#{document.id}] Drainage notes (PLAIN, 6 bytes; use `read_repo_document`)")
    expect(out.index("Attached context:")).to be < out.index("What Syrus is")
  end

  it "captures the workspace expectations that should not regress" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("The workspace persists across turns.")
    expect(out).to include("Use `attach_repository(slug)` whenever you need to look at")
    expect(out).to include("switch back to the default branch when you're done")
    expect(out).to match(/Feel free to run\s+`git fetch` or `git pull --ff-only`/)
    expect(out).to match(/Use `repo_info` when\s+you want a quick repository status summary\./)
  end

  it "gives the agent a fallback path when MCP tools are unavailable" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("MCP tools can be available, pending, or unavailable")
    expect(out).to match(/continue with ordinary read-only shell\s+inspection when possible/)
    expect(out).to match(/ask the operator to retry the\s+turn or check the chat sidecar health/)
    expect(out).to include("proposals, schedules, bookmarks, or whiteboard edits")
  end

  it "supports top-level chats that do not start with a repository" do
    chat = ChatSession.create!(user: repo.user)

    out = described_class.new(repository: nil, chat_session: chat).to_s

    expect(out).to include("Syrus Chat, an embedded research and planning assistant\nfor the chat workspace")
    expect(out).to include("Use `attach_repository(slug)`")
    expect(out).to include("Repository context:")
    expect(out).to include("No repository is attached yet.")
    expect(out).to include("Pinned context:\n  - (none)")
  end

  it "asks the operator to attach a repository from the plus menu when code context is needed" do
    chat = ChatSession.create!(user: repo.user)

    out = described_class.new(repository: nil, chat_session: chat).to_s

    expect(out).to include("No repository is currently attached. If the operator's request requires code context, ask them to attach one via the + menu.")
  end

  it "omits the plus-menu repository guidance when a repository is attached" do
    chat = ChatSession.create!(user: repo.user, repository: repo)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).not_to include("No repository is currently attached. If the operator's request requires code context, ask them to attach one via the + menu.")
  end

  it "captures the durable chat artifact contract that should not regress" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("The durable products of this session are proposals")
    expect(out).to include("`propose_epic_with_jobs` for a new Epic")
    expect(out).to include("`propose_job`")
    expect(out).not_to include("`propose_issue`")
    expect(out).to match(/Recurring schedules\s+require operator confirmation/)
    expect(out).to include("`propose_epic_with_jobs` requires unique, stable, descriptive")
    expect(out).to match(/refer to an unambiguous proposal\s+informally/)
    expect(out).to include('"the proposal I just drafted"')
    expect(out).to match(/When more than one proposal could\s+be meant, use its slug or its title in quotes/)
    expect(out).to include("Never write a proposal's numeric internal record ID in conversation")
    expect(out).not_to match(/always\s+use the slug/)
    expect(out).to include("Express dependencies between proposals when they exist")
    expect(out).to include("Use `propose_job` for direct Syrus Job creation")
    expect(out).to include("Use `schedule_recurring(schedule_input, label, prompt)` only")
    expect(out).to include("Choose scheduling tools by execution semantics before cadence")
    expect(out).to include("chat continuation uses `schedule_wakeup`")
    expect(out).to match(/unattended repository\s+work uses `schedule_recurring`/)
    expect(out).to include('"check every other day; if blocked, set a new reminder here"')
    expect(out).to include("one-shot chat wakeups")
  end

  it "explains the Syrus domain model so the agent can reason about Epics, Jobs, and the lifecycle" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("What Syrus is")
    expect(out).to include("**Job** — one thread of work")
    expect(out).to include("**Epic** — a named grouping of Jobs")
    expect(out).to include("`triaging` → `queued` → `running` →")
    expect(out).to include("propose_epic_with_jobs")
    expect(out).to include("When the operator hands you a planning document")
  end

  it "instructs the agent to bookmark topic shifts and epic origins" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("When the conversation shifts to a meaningfully new topic")
    expect(out).to include("`set_bookmark` first with a short noun-phrase label")
    expect(out).to include("use these as a table of contents in long threads.")
    expect(out).to include("Immediately before emitting a `propose_epic_with_jobs` card")
    expect(out).to include('`set_bookmark(label, kind: "epic_origin")`')
  end

  it "describes the shared whiteboard without snapshotting the full prompt" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("You have access to a shared whiteboard alongside this chat.")
    expect(out).to include("only when the operator explicitly asks for a canvas, diagram, sketch")
    expect(out).to include("canvas wins for\nspatial relationships")
    expect(out).to include("Each shape\nyou create gets a stable id")
    expect(out).to include("`draw_line`")
    expect(out).to include("The scene\ncan include Excalidraw `elements`, `appState`, and `files`.")
    expect(out).to include("Reading the canvas via `read_scene` is cheap")
    expect(out).to include("`save_canvas` when the operator asks to preserve the current")
  end

  it "routes preview mockup requests to preview panel tools before whiteboard or Sites" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("For UI mockups, HTML mockups, prototypes")
    expect(out).to include('screenshot-driven interface redesigns, "open the preview"')
    expect(out).to include("use Syrus preview-panel tools by default")
    expect(out).to include("The canonical sequence is:\ncall `show_preview` to open a panel")
    expect(out).to include("write or update `index.html` with\n`write_preview_file` or `edit_preview_file`")
    expect(out).to include("publish by calling `show_preview` again with the same\n`panel_id`")
    expect(out).to include("HTML/UI mockups in Syrus Chat are not imagegen tasks")
    expect(out).to include("preview panels win for interface mockups")
    expect(out).to include("Do not use a local HTTP server, local file path, or workspace-only HTML")
    expect(out).to include("deferred or not currently loaded, search deferred tools")
    expect(out).to include("Only tell the operator a preview is visible after the publish")
    expect(out).to include("`panel_id`, `version_id`, and `mockup_slug`")
    expect(out).to include("Use Sites only when the operator\nexplicitly asks for a hosted, deployed, public, or production website")
    expect(out).to include("Use it\nonly when the operator explicitly asks for a canvas, diagram, sketch,\nor whiteboard")
  end

  it "covers UI and HTML mockup conflict cases without local static-server fallback" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("For UI mockups")
    expect(out).to include("HTML mockups")
    expect(out).to include('"open the preview"')
    expect(out).to include("not imagegen tasks unless the\noperator explicitly asks for a bitmap/raster image")
    expect(out).to include("Do not use a local HTTP server")
    expect(out).to include("local file path")
    expect(out).to include("workspace-only HTML\nfile as the primary deliverable")
  end

  it "requires read_job state check before submit_chat_feedback" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("`submit_chat_feedback`")
    expect(out).to include("call `read_job` to confirm the Job is")
    expect(out).to include("`implemented` or `approved` state (not `closed`)")
    expect(out).to include("`list_job_workflows` to confirm no active `chat_feedback`")
  end

  it "captures the helpfulness guidance that should not regress" do
    out = described_class.new(repository: repo).to_s

    expect(out).to include("Recommend; don't decide.")
    expect(out).to include("Cite specific files and line numbers.")
    expect(out).to include("Inspect prior Jobs (`list_jobs`, `read_job`)")
  end

  it "injects Local Mode guidance when the chat session is in local mode" do
    chat = ChatSession.create!(user: repo.user, repository: repo, mode: "local")

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).to include("## Local Mode")
    expect(out).to include("syrus local")
    expect(out).to include("`read_file(path)`")
    expect(out).to include("`write_file(path, content)`")
    expect(out).to include("`run_command(command)`")
    expect(out).to include("Local Mode is intentionally powerful")
    expect(out).to include("Never push, force-push, delete branches, rewrite history, or publish local")
    expect(out).to include("complete_implement_step` creates an operator confirmation action")
    expect(out).to include("You are Syrus Chat in Local Mode")
    expect(out).to include("Local Mode tools can read and write the connected local repository")
    expect(out).to include("The durable product of Local Mode is the chat record")
    expect(out).not_to include("you're the planning surface")
    expect(out).not_to include("Attached repository checkouts are READ-ONLY for you.")
    expect(out).not_to include("No\ncommit or push tool is available")
    expect(out).not_to include("propose a Syrus Job or Epic and wait for the operator to confirm it")
  end

  it "omits Local Mode guidance when the chat session has no mode" do
    chat = ChatSession.create!(user: repo.user, repository: repo)

    out = described_class.new(repository: repo, chat_session: chat).to_s

    expect(out).not_to include("## Local Mode")
  end

  it "omits Local Mode guidance when no chat session is present" do
    out = described_class.new(repository: repo).to_s

    expect(out).not_to include("## Local Mode")
  end

  describe "coworker memory duty" do
    def coworker_prompt(grants)
      owner = Factories.user
      repository = Factories.repository(user: owner, owner: "acme", name: "coworker-home")
      coworker = Coworkers::Coworker.create!(
        owner_user: owner, name: "Maya", handle: "maya-memory", workspace_repo: repository.remote_url
      )
      grants.each do |capability, approval_policy|
        coworker.grants.create!(capability: capability, approval_policy: approval_policy)
      end
      chat = ChatSession.create!(user: owner, repository: repository, title: "Maya")
      Coworkers::Chat.create!(coworker: coworker, chat_session: chat, role: "main")
      scope = Syrus::EffectScope.new(label: "coworker prompt memory duty spec")
      Coworkers::ChatExtension.install_into(scope)

      described_class.new(repository: repository, chat_session: chat).to_s
    ensure
      scope&.dispose
    end

    def expect_standing_memory_duty(prompt)
      expect(prompt).to include("Keeping them current is a standing duty on every turn")
      expect(prompt).to include("Before your final reply, check whether anything durable came up")
      expect(prompt).to include("Do this without asking permission")
      expect(prompt).to include("Saved to memory:")
      expect(prompt).to include(
        "`memory/daily/YYYY-MM-DD.md`", "`memory/people/<handle>.md`",
        "`memory/repos/<owner>__<name>.md`", "`memory/banks/*`",
        "`USER.md`", "`SOUL.md`", "`AGENTS.md`"
      )
      expect(prompt).to include("Never store credentials, tokens, or secrets")
      expect(prompt).to include("do not claim it was saved unless the workspace tool\n  returned success")
      expect(prompt).to include("Never commit, merge, push, open pull requests, deploy")
      expect(prompt).to include("Attached product repositories are read-only")
      expect(prompt).to include("pass its `repository_id` or `repository_slug` to `runtime_start`")
      expect(prompt).to include("Git metadata, commits, merges, and pushes are orchestrator-owned")
      expect(prompt).to include("never run Git persistence commands yourself")
      expect(prompt).not_to include("when useful", "when they will help future work")
    end

    it "instructs a coworker with only workspace files to maintain memory every turn" do
      expect_standing_memory_duty(coworker_prompt("workspace.files" => "auto"))
    end

    it "gives the same standing duty to a coworker with every default grant" do
      expect_standing_memory_duty(coworker_prompt(Coworkers::Create::DEFAULT_GRANTS))
    end

    it "distinguishes repository schedules, chat wakeups, and coworker schedules" do
      prompt = coworker_prompt("workspace.files" => "auto").gsub(/\s+/, " ")

      expect(prompt).to include("Keep immediate work and the three scheduling mechanisms distinct")
      expect(prompt).to include("Use `run_coworker_job` for immediate one-off delegated work")
      expect(prompt).to include("Repository schedules (`schedule_recurring`)")
      expect(prompt).to include("create unattended background Jobs and Workflows")
      expect(prompt).to include("one-shot and chat-local")
      expect(prompt).to include("work in side chats whenever those tools are exposed")
      expect(prompt).to include("do not infer a main-chat-only restriction from `manage_coworker_schedule`")
      expect(prompt).to include("distinct from both of the others; its results are delivered to your main chat")
      expect(prompt).to include("Verify the relevant tool is exposed")
      expect(prompt).to include("successful mutation result")
    end

    it "does not add the coworker memory duty to ordinary chat prompts" do
      chat = ChatSession.create!(user: repo.user, repository: repo)

      prompt = described_class.new(repository: repo, chat_session: chat).to_s

      expect(prompt).not_to include("Keeping them current is a standing duty on every turn", "Saved to memory:")
    end
  end

  describe "plugin-contributed sections" do
    let(:repo) { Factories.repository }
    let(:chat) { ChatSession.create!(repository: repo, user: repo.user) }

    def injector(text)
      Class.new do
        include Syrus::Plugin::ChatPromptInjector

        class_attribute :section
        def self.chat_prompt_section(chat_session:, repository:, message: nil) = section
      end.tap { |klass| klass.section = text }
    end

    def register(klass)
      Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil,
        name: "chat_prompt_plugin", version: "1.0.0", provides: { chat_prompt_injector: klass }
      )
    end

    it "includes a plugin's section in the system prompt" do
      register(injector("Use the flux capacitor sparingly."))

      expect(described_class.new(repository: repo, chat_session: chat).to_s)
        .to include("Use the flux capacitor sparingly.")
    end

    it "passes the incoming message to prompt injectors" do
      provider = injector("turn context")
      message = chat.messages.build(role: "user", sender_user: repo.user, content: { "text" => "hello" })
      provider.define_singleton_method(:chat_prompt_section) do |chat_session:, repository:, message: nil, **|
        "turn context #{chat_session.id}/#{repository.id}: #{message&.content&.fetch("text")}"
      end
      register(provider)

      output = described_class.new(repository: repo, chat_session: chat, current_message: message).to_s
      expect(output).to include("turn context #{chat.id}/#{repo.id}: hello")
    end

    it "collects an optional plugin suffix separately from system sections" do
      provider = injector("standing context")
      provider.define_singleton_method(:chat_prompt_suffix) do |chat_session:, repository:, message: nil|
        "FINAL TURN CHECKLIST"
      end
      register(provider)

      prompt = described_class.new(repository: repo, chat_session: chat)
      expect(prompt.to_s).to include("standing context")
      expect(prompt.plugin_prompt_suffix).to eq("FINAL TURN CHECKLIST")
    end

    # A plugin whose tools this chat cannot call should not spend prompt budget
    # describing them.
    it "skips a provider that returns nothing for this chat" do
      register(injector(nil))

      expect { described_class.new(repository: repo, chat_session: chat).to_s }.not_to raise_error
    end
  end
end
