# Portable memory backups

Portable memory backups move one user's durable memories between compatible
memory-store providers. A provider may support export, import, purge, or none
of those operations independently; availability must be checked before use.

The `syrus.memory-backup` version 1 format is a streaming JSONL envelope. It
contains a header, portable records, and a footer with record count, byte count,
and a SHA-256 checksum. Import validates the complete stream, supported version,
schema, checksum, and configured count/size limits before any mutation. A
dry-run follows the same validation and conflict-resolution path without
writing records. Import conflict policy is explicit: `skip`, `overwrite`, or
`fail`. Results separately report created, skipped, conflicted, transformed,
and failed records.

The **Memories** settings page identifies the active provider and exposes only
the operations it declares. An uploaded backup must pass validation and a
dry-run preview before the confirmation action becomes available. Providers
without export or import support remain visible with an explanation rather
than presenting a control that will fail later.

User offboarding records a durable purge operation for stores that declare
per-user purge. Cleanup runs asynchronously on the cleanup queue, records every
attempt and failure, and blocks final user deletion until it completes. An
administrator may explicitly override an unresolved operation with a required,
audited reason. Repeated cleanup attempts are safe; the native Agent Memory
store removes the user's entries locally.

Portable records contain a stable portable UUID, kind, scope, repository
owner/name reference where applicable, content, visibility, confidence,
timestamps, and non-secret provenance. Providers may preserve lossless private
metadata in a namespaced object. The default export excludes credentials,
local database identifiers, audit rows, deleted records, and provider-private
data that was not deliberately namespaced.

This format is not a Local Backups artifact. Local Backups captures a complete
installation recovery point, including authoritative databases and referenced
objects. A portable memory backup restores only memories for one user and
cannot recover a Syrus installation.
