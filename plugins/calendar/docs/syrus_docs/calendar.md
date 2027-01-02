# Operations calendar

The disableable Calendar plugin provides a read-only week and agenda view at `/calendar`. It combines planned work with observed execution state while keeping editing and remediation in the owning feature.

Calendar actions use the browser timezone. Choose date selects a day in its week. Change date range shows the inclusive interval in Agenda. Filter by calendar changes the source filter while keeping category filters. Schedule follow-up opens an editable one-shot task for the focused event’s date or the selected day. It requires Scheduled Tasks and a writable repository.

A range can span up to 42 days of elapsed time. If moving to the next or previous range would exceed that limit when clocks go back, the calendar keeps your selection. Choose a shorter range to continue.

## Event-source extension

A plugin may optionally depend on `calendar` and contribute a provider under `"calendar:event_source"`. Providers implement `calendar_events(user:, starts_at:, ends_at:)` and **must authorize before querying**; returning global data for Calendar to filter is not supported. Queries always have a bounded range (at most 42 days).

Each result supplies stable namespaced `source_id` and `id` values, `kind`, `title`, `starts_at`, `destination_path`, and `state`. It may also supply `ends_at`, actual start/finish timestamps, cadence metadata, and source-specific `metadata`. A provider can expose `estimated_duration_seconds` together with `duration_estimate_provenance` (`representative` or `source`) without coupling Calendar to the provider's records. Calendar validates results, instruments provider calls, and isolates failures so one source cannot remove the rest of the calendar.

Built-in sources show pending chat wakeups only to their owner. Administrators additionally see recurring Solid Queue maintenance definitions and recent observable execution health, including failed executions that need attention. Observation history is bounded per recurring definition so long query ranges cannot load an unbounded queue history. High-frequency definitions appear once behind a compact cadence summary rather than expanding thousands of occurrences or stacking cards ahead of the calendar. Its details open in a scroll-bounded dialog. Lower-frequency definitions are positioned on a fixed 24-hour week grid, and both week and agenda views page through bounded occurrence groups so off-page events are absent from the accessibility tree. Overlaps share horizontal lanes, and event height uses actual or planned duration, a provider estimate, or a 30-minute fallback. Dashed borders mark estimates, whose provenance appears in expanded details. Expand an event to compare planned and actual timestamps and duration, then follow its link to the owning queue or chat. Labels use the browser's named timezone, shown above the calendar.
