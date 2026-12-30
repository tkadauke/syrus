namespace :e2e do
  def enable_e2e_required_plugins!
    %w[
      build_cache
      claude_agent
      codex_agent
      credential_store
      design_docs
      git_history
      k8s_cluster
      mysql_db_browser
      sdlc_pipeline
      spending_insights
      team_directory
      worker_timeline
    ].each do |plugin_name|
      plugin_record = PluginRecord.find_or_create_by!(name: plugin_name)
      plugin_record.update!(enabled: true) unless plugin_record.enabled?
    end
    Syrus::PluginRegistry.clear_plugin_record_cache!
  end

  def enable_e2e_surface_plugins!
    %w[
      build_cache
      credential_store
      git_history
      k8s_cluster
      mysql_db_browser
      spending_insights
      team_directory
      worker_timeline
    ].each do |plugin_name|
      PluginRecord.find_or_create_by!(name: plugin_name).update!(enabled: true)
    end
    Syrus::PluginRegistry.clear_plugin_record_cache!
  end

  desc "Seed deterministic local fixtures for Playwright E2E specs"
  task seed: :environment do
    unless Rails.env.development? || ENV["ALLOW_E2E_SEED"] == "1"
      abort "e2e:seed only runs in development unless ALLOW_E2E_SEED=1 is set"
    end

    # A user's provider-availability thresholds can name a provider whose
    # plugin is disabled -- someone enabled agy_agent once, the demo user's
    # settings picked up "agy", and every later save of that user fails
    # validation. Drop the keys no configured provider answers to.
    known_providers = User.agent_providers.map(&:to_s)
    User.where.not(provider_availability_pause_thresholds: nil).find_each do |user|
      thresholds = user.provider_availability_pause_thresholds.to_h.slice(*known_providers)
      next if thresholds == user.provider_availability_pause_thresholds

      user.update_columns(provider_availability_pause_thresholds: thresholds)
    end

    Rails.application.load_seed
    enable_e2e_required_plugins!

    settings = AppSetting.current
    settings.update!(
      github_app_id: nil,
      github_app_slug: nil,
      github_app_registered_at: nil,
      # The suite drives experimental surfaces, and
      # PluginRegistry#plugin_enabled? refuses an experimental plugin outright
      # while beta mode is off -- before it reads the `enabled` column. Without
      # this, the Agent Insights spec enables the plugin from the admin page,
      # the toggle reports success, and the plugin stays effectively disabled,
      # so neither the Disable button nor the repository's Insights tab appears.
      beta_mode_enabled: true
    )
    Syrus::PluginRegistry.clear_plugin_record_cache!
    Feature.find_or_create_by!(slug: "coding_mode") do |feature|
      feature.category = "Labs"
      feature.name = "Coding Mode"
      feature.description = "Enables Coding Mode for Syrus Chat."
      feature.default_enabled = true
    end.update!(enabled: true)

    demo_user = User.find_by!(email_address: "demo@syrus.local")
    demo_user.update!(
      agent_provider: "codex",
      chat_provider: "codex",
      codex_api_key: "sk-e2e-codex",
      api_token: "syrus_e2e_cli_token",
      landing_paused: false
    )
    demo_epic = Epic.find_by!(repository: Repository.find_by!(owner: "demo", name: "syrus-preview"),
                              title: "Preview the operator workflow")
    demo_epic.update!(state: "done", done_at: demo_epic.done_at || Time.current)
    demo_repo = demo_epic.repository

    coding_chat = ChatSession.find_or_initialize_by(user: demo_user, title: "Coding Mode handoff UI")
    coding_chat.assign_attributes(
      repository: demo_repo,
      mode: "planning",
      pinned: true,
      last_message_at: Time.current,
      coding_checkout_branch: "syrus/e2e-coding-mode",
      coding_checkout_prepare_status: "succeeded",
      coding_checkout_prepare_finished_at: Time.current,
      coding_checkout_uncommitted: true
    )
    coding_chat.save!
    if coding_chat.messages.none?
      coding_chat.messages.create!(
        role: "assistant",
        content: { "text" => "Coding Mode is ready to review the writable checkout state and handoff confirmations." }
      )
    end

    coding_job = Job.find_or_initialize_by(repository: demo_repo, issue_title: "E2E Coding Mode existing Job handoff")
    coding_job.assign_attributes(
      user: demo_user,
      owner_user: demo_user,
      kind: "direct",
      issue_number: nil,
      issue_body: "Seeded existing Job for Coding Mode handoff UI coverage.",
      state: "coding",
      branch_name: "syrus/e2e-existing-job-handoff",
      pr_number: 105,
      linked_chat_id: coding_chat.id,
      agent_provider: "codex",
      priority: "medium",
      credential_mode: demo_repo.credential_mode || "app",
      job_provider_setting: "default",
      stack_base: "auto",
      validity: "valid",
      triaging_reason: "classifier_pending"
    )
    coding_job.save!

    coding_chat.pending_actions.where(action: %w[complete_implement_step submit_coding_changes]).destroy_all
    coding_chat.pending_actions.create!(
      action: "complete_implement_step",
      requested_by: "agent",
      repository: demo_repo,
      payload: { "job_id" => coding_job.id }
    )
    coding_chat.pending_actions.create!(
      action: "submit_coding_changes",
      requested_by: "agent",
      repository: demo_repo,
      payload: {
        "repository_id" => demo_repo.id,
        "branch" => "syrus/e2e-coding-mode",
        "title" => "E2E Coding Mode submitted changes",
        "description" => "Seeded chat-authored work waiting for operator handoff confirmation."
      }
    )

    onboarding_user = User.find_or_initialize_by(email_address: "onboarding@syrus.local")
    onboarding_user.assign_attributes(
      name: "Onboarding Operator",
      first_name: "Onboarding",
      last_name: "Operator",
      global_role: "admin",
      agent_provider: "codex",
      chat_provider: "codex",
      codex_api_key: nil,
      github_token: nil
    )
    onboarding_user.password = "password" if onboarding_user.new_record? || onboarding_user.password_digest.blank?
    onboarding_user.save!

    Repository.find_by(owner: "e2e", name: "needs-onboarding")&.destroy!
    onboarding_user.chat_sessions.where(onboarding: true).destroy_all
    onboarding_user.epics.find_each(&:destroy!)

    # Plugin enablement is instance-wide and sticky: specs that enable their
    # own plugin (or disable another) leave it that way, so the next run's
    # terminal spec finds the Terminal plugin already enabled and fails
    # asserting the disabled state it starts from. Put every plugin back to
    # the default its manifest declares.
    #
    # This used to be a comment with no code under it, and the gap was not
    # visible locally: a developer's instance has the plugins enabled already,
    # so every spec's "enable my plugin first" branch is skipped and passes.
    # CI starts from manifest defaults, takes that branch, and was the only
    # place those specs ran at all -- so five of them failed there while passing
    # locally. Resetting here makes a local run reproduce CI.
    PluginRecord.where("enabled != default_enabled").update_all("enabled = default_enabled")
    # These projects exercise the plugin's product surface rather than the
    # enable/disable control. Boot the preview server with those providers
    # registered now that fresh installations default them to opt-in.
    enable_e2e_required_plugins!

    # The dashboard remembers its smart folder, sort, and filters per user, in
    # the database. Nothing resets it, so a run inherits whatever view the
    # previous run's specs left behind -- the Landing queue folder, a Queue
    # sort -- and specs that look for a Job by row either find a filtered list
    # or one ordered so their fixture sits past the first page. Start every
    # run from the default view a fresh install has.
    User.where(email_address: [ "demo@syrus.local", "ada@syrus.local" ]).update_all(dashboard_preferences: nil)

    # Specs mutate these seeded fixtures (retry a failed step, cancel a queued
    # Job, post review comments). db/seeds.rb creates the failed Workflow only
    # when the Job has none, so a reseed alone does not put any of it back, and
    # the second local run of the suite fails on fixtures the first one
    # consumed. Restore them here, which is what makes repeat runs
    # deterministic.
    demo_repo = Repository.find_by!(owner: "demo", name: "syrus-preview")

    failed_job = Job.find_by(repository: demo_repo, issue_title: "Repair seeded background workflow")
    if failed_job
      failed_job.workflows.order(:id).offset(1).find_each(&:destroy)
      workflow = failed_job.workflows.order(:id).first
      workflow&.update_columns(state: "failed", finished_at: 25.minutes.ago)
      workflow&.steps&.find_each do |step|
        next unless step.kind == "implement"

        step.update_columns(state: "failed", finished_at: 25.minutes.ago)
        step.runs.find_each { |run| run.update_columns(state: "failed", finished_at: 25.minutes.ago) }
      end
      failed_job.update_columns(state: "failed", closure_reason: nil, finished_at: nil)
    end

    cancelled_job = Job.find_by(repository: demo_repo, issue_title: "Coordinate scheduled task rollout")
    cancelled_job&.update_columns(state: "queued", closure_reason: nil, finished_at: nil)

    DiffReviewComment.where(job: demo_repo.jobs).destroy_all

    # The Job page and the dashboard's Landing queue read the landing snapshot
    # the landing queue processor persists; a page that finds it cold only
    # wakes the processor. In production that runs every 30 seconds, but the
    # E2E server runs no queue worker, so a cold snapshot stayed cold and the
    # seeded approved Job never showed its landing-queue notice or blockers.
    # Persist the snapshot a running instance would already have, after every
    # fixture above has been put back.
    LandingQueueProcessor.refresh_snapshot!
    Syrus::PluginRoots.default.built_in_root.glob("*/e2e/seed.rb").sort.each { |fixture| load fixture, true }

    invite_email = "invited-e2e@syrus.local"
    User.find_by(email_address: invite_email)&.destroy!
    Invitation.where(email_address: invite_email).destroy_all
    Invitation.create!(
      email_address: invite_email,
      invited_by: demo_user,
      token: "e2e-invitation-token-0001",
      expires_at: 7.days.from_now
    )
  end
end
