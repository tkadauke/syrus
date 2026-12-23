# Trigger point for `deploy.mode: continuous` — called from `after_success`
# on the landing Workflow templates (Workflows::AutoMerge,
# Workflows::MergeTrain, Workflows::ExternalPrMerge) once a Job (or, for a
# merge train, an Epic's children) has landed. Reads the repository's
# `.syrus.yml` from its default branch through GitHub (the same
# App::DeployAvailability the manual-deploy gate uses), since this can run
# on the web tier and web pods don't mount the worker's on-disk bare clone
# (see "Deploy target" in CLAUDE.md — "Web pods don't need this volume").
#
# All the actual debounce/concurrency/throttle decisions live in
# MaybeDeployJob; this class only decides whether to enqueue one at all.
class DeployContinuousTrigger
  def self.after_landing!(repository)
    enqueue_if_continuous!(repository, trigger: "syrus_landing")
  end

  # The default branch advanced by a commit Syrus did not necessarily land
  # (GitHub `push` webhook or the polling fallback). Only repositories that
  # opted in with `deploy.trigger: [..., push]` deploy on a push; a Syrus
  # landing that also shows up as a push is de-duplicated by MaybeDeployJob
  # (one active deploy per repository, and a sha that was already deployed
  # is never redeployed).
  def self.after_push!(repository)
    enqueue_if_continuous!(repository, trigger: "push")
  end

  # A landing trigger can be consumed while its predecessor is still
  # deploying. Recheck after that deploy finishes; MaybeDeployJob compares
  # the attempted SHA with current HEAD and only launches when HEAD advanced.
  def self.after_deploy!(repository)
    enqueue_if_continuous!(repository)
  end

  private_class_method def self.enqueue_if_continuous!(repository, trigger: nil)
    return unless repository

    deploy_config = App::DeployAvailability.deploy_config(repository)
    return unless deploy_config&.mode == "continuous"
    return if trigger && !deploy_config.trigger?(trigger)

    MaybeDeployJob.perform_later(repository.id)
    true
  end
end
