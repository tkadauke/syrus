# Incidents

Enable **Incidents** in **Admin → Plugins** to browse shared records from
the sidebar or an affected repository. Disabling the plugin hides the pages
and previews while retaining the records.

Use a reference such as `INC-42` in Markdown. The canonical address is
`/incidents/INC-42`. Both `/incidents/chat-replies-stall` and
`/incidents/INC-42-chat-replies-stall` work for a matching slug. Old slugs
keep working after a rename. Changing the title or impact level leaves the
address unchanged.

L1 indicates critical impact, L2 major impact and L3 limited impact. L4
records describe planned work such as a drill or migration and show its
objective. A real outage during a drill needs its own impact record.

Readers of any affected repository can see the shared title and impact or
objective. Only repositories the caller can read appear on the page. A
delegated caller needs an affected repository within its scope and current
read access to that same repository. Removing the last qualifying grant
also removes access to previews.

Archiving a repository retains its links and existing access rules.
Deleting a repository removes its links. If it is the only repository on an
incident, deletion is blocked until the incident has another repository.

## File an incident

Choose **File incident** in the sidebar’s Incidents page or on a repository’s
Incidents tab. The repository tab preselects that repository. Give the
incident a title, select affected repositories and choose a level. You are
the default lead. Selecting another reader as lead does not grant them
approval rights. Filing registers you as a human responder.

For L1–L3, describe the impact. Leave unknown times and causes blank.
You can enter historical start, detection and end times in local time.
Include symptoms, environment, source links and supporting evidence when
available. Share only details suitable for readers of **any** selected
repository. Links do not grant access to private sources.

For L4, choose **Migration** or **Test or drill**. Describe the objective,
scheduled window, success criteria, abort conditions and rollback plan.
You can record the outcome of a past event. Filed plans start as Scheduled.

Choose **Preview filing** to check the audience, reader count and possible
matches in the selected repositories. Edit the draft or open a match to
check for a duplicate. Matches open in a new tab so you keep your draft.
Only **File incident** creates an INC reference.

If an active incident already covers the problem, choose **Select evidence**
beside the match. Keep only the text you want to share. Choose **Preview
evidence** and check the target and reader count. Its audience may differ
from the draft’s. **Attach evidence** adds that text to the incident’s
decision history and closes the filing request without adding a responder.
You need read and write access to at least one of the target’s repositories.
The rest of the draft stays private to the proposal’s audience.

## Agent proposals

In chat, attach the affected repositories and ask the agent to propose
an incident. Expand the proposal card to review it. An authorized operator
can also decide from **Filing requests** after the chat or workflow ends.
Use **Review and edit** to preview changes, or **Dismiss** with a reason.
Each viewer sees the same decision after refresh. A prior version cannot
be filed again.

Chat, coworker and workflow agents use `propose_incident` with a proposal,
rationale, evidence and an idempotency key. Set `preview_only` to true
to check for similar active incidents first. Reuse the key on retries.
A workflow is limited to its repository. Coworkers need the corresponding
repository grant. The originating agent can use `incident_proposal_status`,
`revise_incident_proposal` with a complete replacement and fresh key, or
`withdraw_incident_proposal`. None of these tools can file an incident.

## Human decisions

Open **Incidents → Filing requests** to review a proposed incident before
it has an INC reference. Check the proposed contents, audience, requester,
rationale and evidence. Filing requires read and write access to every
listed repository. Accepting creates one incident and makes the filing
operator a responder. Dismissing requires a reason and creates no incident.

Use **Older requests** to page through requests. **Filing history** shows
completed filings, including denials and withdrawals, separately from pending requests.
When an operator attaches evidence, the original proposal keeps its requester
and evidence. If you can read the target incident, you see **Evidence attached**
and a link to it. Otherwise the proposal appears as **Superseded**.

Open **Decisions** on an incident to see requests and previous outcomes.
Any current human responder with access can confirm resolution, sign the
displayed review or reopen the incident. Sharing history with another
repository also requires write access there. Check the reader counts before
accepting. Only readers with access to the proposed repository can inspect
that request.

Use a signed-in browser session. Agents can propose work, but neither
delegated calls nor API tokens can sign. Requests survive the originating
session and never expire into approval. Human requesters can withdraw
pending requests. A changed incident or audience invalidates the old
confirmation. Review the replacement evidence before deciding again.
A request to reopen an incident invalidates earlier pending review sign-offs.
Check the new impact evidence before requesting another sign-off.
The history retains prior decisions, reasons, actors and times. A decision
authorizes only the change displayed on its card.
