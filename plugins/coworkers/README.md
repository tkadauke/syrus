# Coworkers

Coworkers is an experimental foundation for persistent, named agents owned by
one Syrus user. It provides globally unique handles, explicit capability
grants, workspace identity, appearance, and main or side chat associations.

The plugin is installed with Syrus but disabled by default. A self-hosted
instance must enable beta mode before an administrator can enable it. Enabling
the current foundation does not add creation or execution screens yet; those
operator workflows arrive with later Coworkers capabilities.

Existing chats are unchanged. A chat without an explicit coworker association
continues to resolve to Syrus, the built-in engineer. Disabling the plugin
removes its runtime chat and mention contributions without deleting its stored
records.

When enabled, coworker chats are decorated and filterable across Syrus search.
Chat owners may also grant one of their own coworkers read-only access to a
chat. The coworker's chat tools remain grant-gated and cannot post to arbitrary
chats.

## Repair archived main chats

After upgrading an installation where an owner could archive a main chat
independently, run `bin/rails syrus:repair_coworker_main_chats` once with the
plugin enabled. It restores soft-deleted main sessions of active and paused
coworkers in place and makes them visible to their owners. It skips archived
coworkers, live chats and secondary chats. Repeating the command is safe.
