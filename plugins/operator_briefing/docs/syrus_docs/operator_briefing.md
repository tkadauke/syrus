# Operator Briefing

Operator Briefing is bundled as a disabled-by-default observability plugin.
When enabled, it adds a top-level `/briefing` sidebar page and a
per-repository `briefing_generate` infrastructure Job kind.

The `/briefing` page is scoped to the signed-in operator. It seeds a
disabled `BriefingSubscription` row for every repository visible to that
operator through repository or team membership so the Settings modal can show
toggles without opting the operator into scheduled work. The page renders one
underline-tab per enabled repository. Subscription and source preferences live
behind the Settings modal, and archived briefings live at `/briefing/history`.
Each Briefing has its own `BRIEFING-<id>` slug so chats, history cards, and
MCP tools can point at the Briefing directly instead of only naming the
underlying Job.

The main payload includes full content only for each repository's current
briefing. Archived entries are lightweight identity, window, and Job metadata;
the history page requests the selected archived briefing's content on demand.
Topic pages return the latest three revisions and use a revision cursor to load
older pages. Subscription, source-preference, feedback, regeneration, and dive
mutations return only the record or launch result they changed instead of
repeating the main briefing payload.

In Go to… under **All**, search by topic title to open a topic directly.
The repository and topic slug distinguish topics with the same title. Only
topics in repositories you belong to directly or through a team appear.
Searching leaves briefing bodies private and never starts generation.

The generation pipeline creates one `Briefing` wrapper per
`briefing_generate` Job and one `BriefingRevision` per generation Workflow.
Generation appends blocks progressively through `submit_briefing_block` and
broadcasts each block over `AppEvents`, so the `/briefing` page refetches
and assembles the new revision while regeneration is still running. The current
live/archived state is the Job state: live briefings are open Jobs, and
archived briefings are closed Jobs. Creating a new briefing for the same
operator and repository closes any previous live briefing with
`briefing_superseded`, freezing its latest revision into history.

Scheduled generation is opt-in and activity-gated. A scheduled pass only
considers operators with at least one enabled repository subscription, then only
creates a new briefing when Jobs or Workflows exist for the repository after
that repository's last closed briefing. Scheduled passes re-check current
repository access and disable stale enabled subscriptions for repositories the
operator can no longer see. Manual regeneration bypasses this activity gate but
does not enable future scheduled generation by itself.
`BriefingSettings` stores each
operator's cron-like cadence, budget-gating flag, and optional agent provider
override. A five-field cadence is interpreted in UTC, not in the server's
local timezone, so the same expression names the same instant on every
deployment; the default `0 9 * * 1` therefore fires Mondays at 09:00 UTC. A
cadence that carries its own timezone field is honored as written. There is
no per-operator timezone yet. Budget-gating is best-effort for now: Syrus tracks spend, but it does
not yet expose a remaining-budget allowance primitive for the plugin to compare
against, so the gate currently records that no hard allowance is available and
fails open.

The `briefing_generate` Workflow runs `prepare -> briefing_generate_run`. The
generation step is agentic and read-only: the agent uses `read_briefing_git_diff`
for repository changes, `list_briefing_recent_workflows` for completed Workflows in the
briefing window, artifact/transcript tools for evidence, and Design Docs'
`list_design_docs` / `read_design_doc` workflow tools for blocked-on-you
threads. The agent looks directly for notable-change signals in those sources,
including dependencies, schema/migrations, public interfaces, weakened tests,
convention deviations, and security-sensitive paths. It emits typed content
through `submit_briefing_block`.

`list_briefing_recent_workflows` uses one-based pagination with a maximum page
of 10,000. Ordinary pages beyond the briefing's result set return an empty
list; larger values are capped before the tool calculates its SQL offset.

The plugin owns these data-layer tables:

- `operator_briefing_briefings` wraps the per-repository `briefing_generate` Job.
- `operator_briefing_revisions` stores typed content blocks. This phase
  renders `narrative`, `chart`, `image`, `artifact`, and `link_card` blocks.
  Image and artifact blocks are read-only references to existing
  `typed_artifacts` captured by the Workflow being summarized; briefing
  generation never regenerates or uploads fresh artifacts for the main page.
- `operator_briefing_items` stores notable items connected to a briefing.
- `operator_briefing_topics`, `operator_briefing_topic_revisions`, and
  `operator_briefing_topic_links` store durable wiki-style dive pages and their
  links back to the Briefing Jobs that spawned them. Topic rows are scoped to a
  repository and outlive any single briefing period.
- `operator_briefing_subscriptions` stores per-operator repository opt-in.
- `operator_briefing_settings` stores per-operator cadence and generation
  settings.
- `operator_briefing_source_preferences` stores confirmed per-operator source
  preferences plus pending AI suggestions. Defaults are seeded on first payload
  read with every source enabled; AI suggestions remain pending until the
  operator confirms them.
- `operator_briefing_feedbacks` stores explicit thumbs/note feedback on a
  Briefing or item. Creating feedback writes a global `user_pref` memory
  through Agent Memory so future briefing generation reads personalization from
  the same memory system as Agent Insights.

The first "blocked on you" source uses Design Docs workflow MCP access:
`OperatorBriefing::BlockedDesignDocThreads` finds open design-doc threads
visible to an operator whose latest comment is not by that operator, and the
generation agent decides which ones look blocked on that operator.

Narrative blocks may include a small capped set of dive-candidate spans. The
page renders those spans with a dashed underline and marker; clicking one
starts a `briefing_dive` follow-up Workflow on the same live Briefing Job.
Selecting arbitrary text in the briefing surfaces the same "More info"
affordance and starts the same dive workflow. The chain is
`prepare → briefing_dive_investigate → submit_dive_report`; the report step
exposes `read_briefing`, `list_briefing_topics`, `read_briefing_topic`, and
`submit_dive_report` so the agent checks existing topics before creating a new
wiki page. Completed dives use
`OperatorBriefing::InterestSignal.record_dive_completed!` to write the same
kind of global `user_pref` memory with higher confidence than explicit
feedback.

The "Discuss this" action resolves chat in this order: the most recent chat
with confirmed proposal lineage for the briefing Job, then a recent chat with
the repository attached, then a new chat. Every branch adds a short context
message before waking the chat agent.

Generation reads `OperatorBriefing::SourcePreference.effective_for_user` before
building a revision prompt. Disabled sources are called out for the generation
agent, and the user's Agent Memory prompt context is loaded into the same prompt
so explicit feedback and future dive signals use the same personalization input.

## Briefing actions

**Manage subscription** opens repository subscriptions. **Customize
sources** opens source preferences. **Confirm sources** asks you to confirm
a pending source suggestion. **Regenerate briefing** requires confirmation
and an active subscription.

Choose a live briefing to **Discuss in chat** or **Send feedback**.
**Dive deeper** requires a generated revision and opens a form for the
topic to investigate. If a new revision replaces the one you opened or you
unsubscribe, reopen the current briefing before submitting.
