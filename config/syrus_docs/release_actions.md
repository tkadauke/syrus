# Administrator actions for plugins and infrastructure

In **Actions**, search for a plugin or infrastructure command. Only administrators
can use these commands. If a selection expires, reopen Actions and select the
current target. A registry added again at the same URL needs a fresh selection.

- **Admin → Plugins** lets you configure enabled plugins, clear eligible local
  quarantines, and manage registries. **Edit registry** enables or disables a
  source. Environment-managed sources are read-only. You can disable the
  canonical registry but cannot remove it.
- Stage an installation, stored release, or removal, then review the capability
  changes. **Confirm staged changes** opens one pending change for approval.
  Discard a pending change to leave the installed version in place.
  **Delete release** requires a separate confirmation for an unused release.
  If the selection expires, choose **Close** and select the item again.
  Importing a lockfile stages changes and can replace pending work.
  Export a lockfile to preserve the current selection. Publish the desired
  revision before applying it. Applying the revision requests a fleet restart.
- **Environment operations** lets you audit or reconcile runtime images and
  cancel live builds. Review the platform and digest before promoting a
  coworker base or rolling back to a retired release. Changing the support
  deadline affects existing environments. Revocation blocks new launches and
  severe revocation can also stop running turns.
- **Publish macOS worker release** accepts a signed archive and its SHA-256
  digest for a new Git revision. Publication leaves the active release unchanged.
  **Activate release** starts an immediate rollout to all macOS workers.
  For a manual rollout, drain a worker to stop new assignments and advance
  the rollout as existing work finishes. Clearing a drain allows new work.
  Force termination can interrupt running work and requires confirmation for
  the current drain and active revision. A new drain needs fresh approval.
