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

## Human decisions

Open **Incidents → Filing requests** to review a proposed incident before
it has an INC reference. Check the proposed contents, audience, requester,
rationale and evidence. Filing requires read and write access to every
listed repository. Accepting creates one incident and makes the filing
operator a responder. Denying requires a reason and creates no incident.

Use **Older requests** to page through requests. **Filing history** shows
completed filings, including denials and withdrawals, separately from pending requests.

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
