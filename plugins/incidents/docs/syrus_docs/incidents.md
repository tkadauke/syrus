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
