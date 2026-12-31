require "digest"

class SmartFolder < ApplicationRecord
  include TracksCommittedColumns

  after_commit :invalidate_dashboard_chrome_cache, if: :committed_columns
  # `visibility` controls where each built-in renders in the sidebar:
  #   :always       — pinned to the top of the sidebar regardless of count.
  #   :when_present — shown only when the count is non-zero (unless it's
  #                   the active folder, so the operator can navigate away).
  #   :on_demand    — tucked into the "More" disclosure at the bottom of
  #                   the sidebar; still available via direct URL and via
  #                   the attention dropdown.
  # Each built-in's `filter` is a Filters::Ast tree (JSON-friendly).
  # The attention preset chip carries today's union/composite logic
  # internally; over time these can decompose into primitive chip
  # combinations as the chip vocabulary grows.
  def self.attention_preset_filter(preset)
    {
      "and" => [
        { "field" => "attention", "op" => "is", "value" => preset }
      ]
    }
  end

  # Like attention_preset_filter but also pins the results to user-facing
  # job kinds (issue, cron, direct). All predefined job smart folders use
  # this so system/infrastructure jobs (main_grader) don't clutter the
  # operator's normal workflow views. The "All jobs" link uses no filter
  # and deliberately bypasses this restriction.
  def self.user_job_attention_preset_filter(preset)
    {
      "and" => [
        { "field" => "attention", "op" => "is", "value" => preset },
        { "field" => "job_type", "op" => "is", "value" => "user" },
        { "field" => "owner_user_id", "op" => "is", "value" => "me" }
      ]
    }
  end

  # Like user_job_attention_preset_filter but scopes to jobs where the
  # current user's approval would satisfy the review policy
  # (Filters::Chips::Jobs::EligibleApprover) instead of raw ownership.
  # Inbox is the only builtin that needs this: a repo owner/collaborator
  # whose approval would count should see the job in their Inbox even if
  # they didn't personally trigger it. Every other builtin keeps using
  # owner_user_id via user_job_attention_preset_filter.
  def self.user_job_eligible_approver_preset_filter(preset)
    {
      "and" => [
        { "field" => "attention", "op" => "is", "value" => preset },
        { "field" => "job_type", "op" => "is", "value" => "user" },
        { "field" => "eligible_approver", "op" => "is", "value" => "me" }
      ]
    }
  end

  def self.epic_attention(preset)
    attention_preset_filter(preset)
  end

  def self.workflow_attention(preset)
    attention_preset_filter(preset)
  end

  JOB_BUILTINS = [
    # First item under "More" — the unfiltered list is useful for lookups
    # but too broad to occupy prime sidebar real estate. Uses no filter so
    # all job kinds appear (including system/infrastructure kinds that the
    # attention-preset folders hide).
    { key: "all_jobs",         name: "All jobs",               visibility: :on_demand,    filter: { "and" => [] } },

    # Tier 1: high-priority alerts. Each appears above the fold only
    # when populated — so an empty sidebar means there's nothing
    # urgent. When populated, they sit near the top where the
    # operator will notice them.
    { key: "backlogged_jobs",  name: "Backlog",                visibility: :when_present, filter: user_job_attention_preset_filter("backlog") },
    { key: "triaging",         name: "Triaging",               visibility: :when_present, filter: user_job_attention_preset_filter("triaging") },
    { key: "pinned",           name: "Pinned",                 visibility: :when_present, filter: user_job_attention_preset_filter("pinned") },
    { key: "in_progress",      name: "In progress",            visibility: :when_present, filter: user_job_attention_preset_filter("in_progress") },
    { key: "waiting_for_answer", name: "Waiting for your answer", visibility: :when_present, filter: {
      "and" => [
        { "field" => "has_open_agent_question", "op" => "is_true", "value" => nil },
        { "field" => "job_type", "op" => "is", "value" => "user" },
        { "field" => "owner_user_id", "op" => "is", "value" => "me" }
      ]
    } },
    { key: "paused",           name: "Paused",                 visibility: :when_present, filter: user_job_attention_preset_filter("paused") },
    { key: "queued",           name: "Queued",                 visibility: :when_present, filter: user_job_attention_preset_filter("queued") },
    { key: "invalid",          name: "Invalid",                visibility: :when_present, filter: user_job_attention_preset_filter("needs_review") },
    { key: "awaiting_epic",    name: "Awaiting Epic",          visibility: :when_present, filter: user_job_attention_preset_filter("awaiting_epic") },

    # Tier 2: always-on routing.
    { key: "inbox",            name: "Inbox",                  visibility: :always,       filter: user_job_eligible_approver_preset_filter("inbox") },
    { key: "landing_queue",    name: "Landing queue",          visibility: :when_present, filter: user_job_attention_preset_filter("landing_queue") },
    { key: "just_failed",      name: "Just failed",            visibility: :when_present, filter: user_job_attention_preset_filter("just_failed") },
    { key: "blocked",          name: "Blocked",                visibility: :when_present, filter: user_job_attention_preset_filter("blocked") },
    { key: "investigations",   name: "Investigations",         visibility: :when_present, filter: user_job_attention_preset_filter("investigations") },

    # Tier 2.5: delivery-track surfaces. Only ever populated for
    # repositories that have opted into `delivery.promotion`/`hotfix_sync`/
    # `upstream_export` — invisible (:when_present) on every other repository.
    { key: "waiting_for_upstream",     name: "Waiting for upstream",     visibility: :when_present, filter: user_job_attention_preset_filter("waiting_for_upstream") },
    { key: "promotion_pending",        name: "Promotion pending",        visibility: :when_present, filter: user_job_attention_preset_filter("promotion_pending") },
    { key: "delivery_needs_attention", name: "Delivery needs attention", visibility: :when_present, filter: user_job_attention_preset_filter("delivery_needs_attention") },

    # Tier 3: historical lookups, tucked into "More" disclosure.
    { key: "stale",            name: "Stale",                  visibility: :on_demand,    filter: user_job_attention_preset_filter("stale") },
    { key: "merged_this_week", name: "Merged this week",       visibility: :on_demand,    filter: user_job_attention_preset_filter("merged_this_week") }
  ].freeze
  BUILTIN_DEFINITIONS = JOB_BUILTINS

  def self.epic_attention_with_owner(preset)
    { "and" => [ { "field" => "attention", "op" => "is", "value" => preset }, { "field" => "owner_user_id", "op" => "is", "value" => "me" } ] }
  end

  EPIC_BUILTINS = [
    { key: "epics_mine",          name: "My epics",      visibility: :always,       filter: { "and" => [ { "field" => "owner_user_id", "op" => "is", "value" => "me" } ] } },
    { key: "epics_claimable",     name: "Claimable",     visibility: :always,       filter: { "and" => [ { "field" => "owner_user_id", "op" => "is", "value" => "unclaimed" }, { "field" => "state", "op" => "is_one_of", "value" => %w[backlog ready] } ] } },
    { key: "epics_in_progress",   name: "In progress",   visibility: :always,       filter: epic_attention_with_owner("in_progress") },
    { key: "epics_ready",         name: "Ready",         visibility: :when_present, filter: epic_attention_with_owner("ready_to_start") },
    { key: "epics_blocked",       name: "Blocked",       visibility: :when_present, filter: epic_attention_with_owner("blocked_by_dependency") },
    { key: "epics_stalled",       name: "Stalled",       visibility: :when_present, filter: epic_attention_with_owner("stalled") },
    { key: "epics_empty",         name: "Empty",         visibility: :on_demand,    filter: epic_attention_with_owner("empty") },
    { key: "epics_recently_done", name: "Recently done", visibility: :on_demand,    filter: epic_attention_with_owner("recently_done") },
    { key: "epics_archived",      name: "Archived",      visibility: :on_demand,    filter_bar_preset: true, filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "archived" } ] } }
  ].freeze

  WORKFLOW_BUILTINS = [
    { key: "workflows_running",     name: "Running",     visibility: :always,       filter: workflow_attention("running") },
    { key: "workflows_stuck",       name: "Stuck",       visibility: :when_present, filter: workflow_attention("stuck") },
    { key: "workflows_just_failed", name: "Just failed", visibility: :when_present, filter: workflow_attention("just_failed") },
    { key: "workflows_queued",      name: "Queued",      visibility: :on_demand,    filter: workflow_attention("queued") }
  ].freeze

  ADMIN_USER_BUILTINS = [
    { key: "admins",               name: "Admins",               visibility: :on_demand,    filter: { "and" => [ { "field" => "admin", "op" => "is", "value" => true } ] } },
    { key: "missing_github_token", name: "Missing GitHub token", visibility: :when_present, filter: { "and" => [ { "field" => "has_github_token", "op" => "is", "value" => false } ] } },
    { key: "missing_claude_token", name: "Missing Claude token", visibility: :when_present, filter: { "and" => [ { "field" => "has_claude_token", "op" => "is", "value" => false } ] } },
    { key: "gh_rate_low",          name: "Rate limit low",       visibility: :when_present, filter: { "and" => [ { "field" => "gh_rate", "op" => "is", "value" => "low" } ] } }
  ].map { |definition| definition.merge(filter_bar_preset: true).freeze }.freeze

  SPAWNED_PROCESS_BUILTINS = [
    { key: "running",         name: "Running",         visibility: :always,       filter: { "and" => [ { "field" => "state", "op" => "is", "value" => "running" } ] } },
    { key: "stale",           name: "Stale",           visibility: :when_present, filter: { "and" => [ { "field" => "stale", "op" => "is", "value" => "true" } ] } },
    # `outcome`, not `state`: the spawned-process state chip only knows
    # running/finished, so filtering it by "failed" compiled to `1=0` and this
    # folder could never match. Being :when_present, it was then hidden on
    # every render — silently invisible rather than visibly broken.
    { key: "recently_failed", name: "Recently failed", visibility: :when_present, filter: { "and" => [ { "field" => "outcome", "op" => "is", "value" => "failed" }, { "field" => "started_at", "op" => "within_last", "value" => { "n" => 1, "unit" => "hours" } } ] } }
  ].map { |definition| definition.merge(filter_bar_preset: true).freeze }.freeze

  ADMIN_QUEUE_BUILTINS = [
    { key: "failed_today",     name: "Failed today",     visibility: :always,       filter: { "and" => [ { "field" => "failed_since", "op" => "within_last", "value" => { "n" => 1, "unit" => "days" } } ] } },
    { key: "failed_this_hour", name: "Failed this hour", visibility: :when_present, filter: { "and" => [ { "field" => "failed_since", "op" => "within_last", "value" => { "n" => 1, "unit" => "hours" } } ] } },
    { key: "admin_queue_runs",    name: "Runs",    visibility: :always, filter: { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "runs" } ] } },
    { key: "admin_queue_merges",  name: "Merges",  visibility: :always, filter: { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "merges" } ] } },
    { key: "admin_queue_chat",    name: "Chat",    visibility: :always, filter: { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "chat" } ] } },
    { key: "admin_queue_videos",  name: "Videos",  visibility: :always, filter: { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "videos" } ] } },
    { key: "admin_queue_control_plane", name: "Control plane", visibility: :always, filter: { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "control_plane" } ] } },
    { key: "admin_queue_polling", name: "Polling", visibility: :always, filter: { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "polling" } ] } },
    { key: "admin_queue_indexing", name: "Indexing", visibility: :always, filter: { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "indexing" } ] } },
    { key: "admin_queue_cleanup", name: "Cleanup", visibility: :always, filter: { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "cleanup" } ] } },
    { key: "admin_queue_low_priority_maintenance", name: "Low-priority maintenance", visibility: :always, filter: { "and" => [ { "field" => "queue_name", "op" => "is", "value" => "low_priority_maintenance" } ] } }
  ].map { |definition| definition.merge(filter_bar_preset: true).freeze }.freeze

  # Repositories index folders. "All" is a real (unfiltered) builtin row here
  # rather than the bypass-link pattern Dashboard's "All jobs"/etc. use, so
  # archive can move entirely into per-folder scope: selecting "Archived"
  # is the only way to see archived repositories, and "All" genuinely means
  # every accessible repository, active or archived. "Recent" is a fixed,
  # non-adjustable 30-day job-activity window -- not a user-editable knob --
  # so it stays a builtin rather than exposing the underlying date chip.
  REPOSITORY_BUILTINS = [
    { key: "repositories_all",      name: "All",      visibility: :always, filter: { "and" => [] } },
    { key: "repositories_recent",   name: "Recent",   visibility: :always, filter: { "and" => [ { "field" => "last_job_activity_at", "op" => "within_last", "value" => { "n" => 30, "unit" => "days" } } ] } },
    { key: "repositories_archived", name: "Archived", visibility: :always, filter: { "and" => [ { "field" => "archived", "op" => "is", "value" => true } ] } }
  ].freeze

  BUILTINS_BY_SUBJECT = {
    "job" => JOB_BUILTINS,
    "epic" => EPIC_BUILTINS,
    "workflow" => WORKFLOW_BUILTINS,
    "admin_user" => ADMIN_USER_BUILTINS,
    "admin_queue" => ADMIN_QUEUE_BUILTINS,
    "spawned_process" => SPAWNED_PROCESS_BUILTINS,
    "repository" => REPOSITORY_BUILTINS
  }.freeze

  @registered_subjects = {}

  # Returns the teardown that deregisters this subject again. Deregistering
  # only removes the *definition*; any rows already materialised by
  # ensure_builtins! stay, because disabling a plugin must not delete data
  # (Principle 6 — purge is the separate, explicit step).
  def self.register_subject!(subject, builtins: [], path: nil, label: nil, navigation: {}, effective_filter_contract:)
    unless effective_filter_contract == :smart_folder_resolution
      raise ArgumentError, "SmartFolder subjects must use the smart_folder_resolution effective-filter contract"
    end

    key = subject.to_s
    previous = @registered_subjects[key]
    @registered_subjects[key] = {
      builtins: Array(builtins).map { |definition| definition.reverse_merge(filter_bar_preset: true).freeze }.freeze,
      path: path,
      label: label,
      navigation: navigation.freeze,
      effective_filter_contract: effective_filter_contract
    }.freeze

    -> { previous ? @registered_subjects[key] = previous : @registered_subjects.delete(key) }
  end

  def self.registered_subjects
    Syrus::Installer.sync!
    @registered_subjects
  end

  def self.subject_types
    (SUBJECT_TYPES + registered_subjects.keys).uniq
  end

  def self.builtins_by_subject
    BUILTINS_BY_SUBJECT.merge(registered_subjects.transform_values { |definition| definition.fetch(:builtins) })
  end

  def self.builtins_for_subject(subject)
    builtins_by_subject.fetch(subject.to_s)
  end

  # Filter subjects and persisted-folder subjects normally share a name. A
  # few older plugin surfaces predate that convention, so preset compilation
  # may fall back to a globally unique registered key. Stable preset keys are
  # therefore part of the registration contract; an ambiguous key is not a
  # valid cross-subject fallback.
  def self.builtin_definition(subject:, key:)
    direct = begin
      builtins_for_subject(subject).find { |candidate| candidate.fetch(:key).to_s == key.to_s }
    rescue KeyError
      nil
    end
    return direct if direct

    matches = builtins_by_subject.values.flatten.select { |candidate| candidate.fetch(:key).to_s == key.to_s }
    matches.one? ? matches.first : nil
  end

  def self.filter_bar_preset?(definition)
    definition[:filter_bar_preset] == true
  end

  def self.path_for_subject(subject, **query)
    path = registered_subjects.dig(subject.to_s, :path)
    return path.call(**query) if path.respond_to?(:call)

    nil
  end

  def self.label_for_subject(subject)
    registered_subjects.dig(subject.to_s, :label) || subject.to_s.humanize
  end

  def self.builtin_key_for(subject_type, name)
    builtins_by_subject.fetch(subject_type.to_s, []).find { |definition| definition.fetch(:name) == name }&.fetch(:key)
  end

  EPIC_BUILTIN_DEFINITIONS = EPIC_BUILTINS
  WORKFLOW_BUILTIN_DEFINITIONS = WORKFLOW_BUILTINS
  ADMIN_USER_BUILTIN_DEFINITIONS = ADMIN_USER_BUILTINS
  ADMIN_QUEUE_BUILTIN_DEFINITIONS = ADMIN_QUEUE_BUILTINS
  SPAWNED_PROCESS_BUILTIN_DEFINITIONS = SPAWNED_PROCESS_BUILTINS
  REPOSITORY_BUILTIN_DEFINITIONS = REPOSITORY_BUILTINS

  KINDS = %w[ builtin user_defined ].freeze
  SUBJECT_TYPES = %w[ job epic workflow admin_user admin_queue spawned_process repository ].freeze

  # Shared cap for scanning smart folder membership counts. Any
  # Filters::BaseFilter#capped_count call stops scanning at COUNT_CAP + 1
  # rows regardless of true match count, so a folder count query never
  # scales with true backlog size.
  COUNT_CAP = 1_000

  belongs_to :user, optional: true

  def invalidate_dashboard_chrome_cache
    user_id ? App::DashboardChromeCache.invalidate_user!(user_id) : App::DashboardChromeCache.invalidate_all!
  end

  # MySQL 8 rejects defaults on JSON columns, so seed an empty filter
  # on initialize for new records — keeps `filter: {}` working as the
  # implicit default the migration used to provide.
  after_initialize :seed_defaults, if: :new_record?

  enum :kind, { builtin: "builtin", user_defined: "user_defined" }, validate: true

  validates :name, presence: true
  validates :kind, presence: true, inclusion: { in: KINDS }
  validates :subject_type, presence: true, inclusion: { in: ->(_) { SmartFolder.subject_types } }
  validates :filter, presence: true
  validates :name, uniqueness: { scope: [ :user_id, :subject_type ] }
  validate :builtin_owner_and_user_defined_owner

  scope :for_subject, ->(subject) { where(subject_type: subject.to_s) }
  scope :builtins, ->(subject = :job) { for_subject(subject).builtin.where(user_id: nil).order(:position, :id) }
  scope :for_user, ->(user, subject: :job) { for_subject(subject).user_defined.where(user: user).order(:position, :id) }
  scope :built_in_sidebar_order, -> { builtin.where(user_id: nil).order(:position, :id) }

  def self.ensure_builtins!
    builtins_by_subject.each do |subject, definitions|
      ensure_builtin_set!(subject, definitions)
    end
  end

  # Navigation needs numeric URLs before a dashboard has ever been visited.
  # Only create requested, registered defaults. Leave edits, duplicate cleanup
  # and retirement to the normal dashboard reconciliation under the same lock.
  def self.materialize_missing_builtins!(subject, names)
    definitions = builtins_for_subject(subject)
    with_builtin_reconcile_lock(subject) do
      existing = builtins(subject).where(name: names).pluck(:name)
      missing = names - existing
      rows = definitions.each_with_index.filter_map do |definition, position|
        next unless missing.include?(definition.fetch(:name))

        { kind: "builtin", subject_type: subject, position:, name: definition.fetch(:name), filter: definition.fetch(:filter) }
      end
      insert_all!(rows) if rows.any?
    end
  end

  def self.ensure_builtins_for_subject!(subject)
    subject = subject.to_s
    ensure_builtin_set!(subject, builtins_for_subject(subject))
  end

  def self.ensure_epic_builtins!
    ensure_builtin_set!(:epic, EPIC_BUILTIN_DEFINITIONS)
  end

  def self.ensure_workflow_builtins!
    ensure_builtin_set!(:workflow, WORKFLOW_BUILTIN_DEFINITIONS)
  end

  def self.ensure_admin_user_builtins!
    ensure_builtin_set!(:admin_user, ADMIN_USER_BUILTIN_DEFINITIONS)
  end

  def self.ensure_admin_queue_builtins!
    ensure_builtin_set!(:admin_queue, ADMIN_QUEUE_BUILTIN_DEFINITIONS)
  end

  def self.ensure_spawned_process_builtins!
    ensure_builtin_set!(:spawned_process, SPAWNED_PROCESS_BUILTIN_DEFINITIONS)
  end

  # Reconciliation is called on every dashboard/admin request that renders
  # a smart-folder sidebar (see App::DashboardPayload#call), but the
  # built-in definitions only ever change on deploy. Re-running the full
  # select/assign/save/destroy_all sweep on every request was showing up
  # as one of the hottest SQL fingerprints in performance diagnostics.
  # Cache "already reconciled" per subject; the cache key folds in a
  # content digest of the definitions so a deploy that changes them busts
  # the cache immediately instead of waiting out the TTL. Uses a content
  # digest rather than Ruby's Object#hash: Object#hash is seeded per
  # process, so two pods (or two restarts of the same pod) would compute
  # different keys for identical definitions and never share the cached
  # reconciliation through Rails.cache (solid_cache, shared across pods
  # in production).
  BUILTIN_RECONCILE_CACHE_TTL = 10.minutes
  BUILTIN_RECONCILE_LOCK_TIMEOUT = 5

  def self.ensure_builtin_set!(subject, definitions)
    subject = subject.to_s
    cache_key = [ "smart_folder/builtins_reconciled", subject, Digest::SHA256.hexdigest(definitions.to_json) ].join("/")
    return true if Rails.cache.read(cache_key)

    reconciled = with_builtin_reconcile_lock(subject) do
      reconcile_builtin_set!(subject, definitions)
      Rails.cache.write(cache_key, true, expires_in: BUILTIN_RECONCILE_CACHE_TTL)
    end

    reconciled || builtin_set_reconciled?(subject, definitions)
  end

  def self.with_builtin_reconcile_lock(subject)
    return yield unless connection.adapter_name.match?(/mysql/i)

    lock_name = "syrus:smart_folder:#{Digest::SHA256.hexdigest(subject)[0, 40]}"
    acquired = connection
      .select_value("SELECT GET_LOCK(#{connection.quote(lock_name)}, #{BUILTIN_RECONCILE_LOCK_TIMEOUT})")
      .to_i == 1
    return false unless acquired

    yield
    true
  ensure
    connection.select_value("SELECT RELEASE_LOCK(#{connection.quote(lock_name)})") if acquired
  end

  def self.reconcile_builtin_set!(subject, definitions)
    existing_by_name = canonical_builtin_rows_by_name(subject)

    definitions.each_with_index do |definition, index|
      name = definition.fetch(:name)
      existing_by_name[name] = reconcile_builtin_definition!(subject, definition, index, existing_by_name[name])
    end

    # Sweep retired built-ins so they don't keep appearing in the
    # sidebar after we remove or rename a definition. ("Awaiting your
    # move" used to live here; its filter resolved to relation.none.)
    builtin.where(user_id: nil, subject_type: subject).where.not(name: definitions.map { |d| d.fetch(:name) }).destroy_all
  end

  def self.reconcile_builtin_definition!(subject, definition, index, folder = nil)
    name = definition.fetch(:name)
    attempts = 0

    begin
      folder ||= new(user_id: nil, subject_type: subject, name: name)
      folder.assign_attributes(
        kind: "builtin",
        subject_type: subject,
        filter: definition.fetch(:filter),
        position: index
      )
      folder.save! if folder.changed? || folder.new_record?
      folder
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      attempts += 1
      raise if attempts > 3

      connection.clear_query_cache
      folder = canonical_builtin_rows_by_name(subject)[name]
      raise unless folder

      retry
    end
  end

  def self.builtin_set_reconciled?(subject, definitions)
    expected_names = definitions.map { |definition| definition.fetch(:name) }
    counts = builtin.where(user_id: nil, subject_type: subject, name: expected_names).group(:name).count

    expected_names.all? { |name| counts[name] == 1 }
  end

  def self.canonical_builtin_rows_by_name(subject)
    builtin.where(user_id: nil, subject_type: subject).order(:position, :id).group_by(&:name).transform_values do |folders|
      keeper = folders.max_by(&:id)
      (folders - [ keeper ]).each(&:destroy!)
      keeper
    end
  end

  # Sidebar tier for this folder — see BUILTIN_DEFINITIONS for the
  # tier semantics. User-defined folders aren't classified.
  def visibility
    return :user_defined unless builtin?

    self.class.builtins_by_subject.fetch(subject_type, []).find { |definition| definition.fetch(:name) == name }&.fetch(:visibility) || :on_demand
  end

  # Returns the attention-preset value for this folder if its filter
  # is "and-of-an-attention-chip" (today's built-in shape). nil for
  # folders without an attention chip — typically user-defined.
  def attention_preset
    return nil unless filter.is_a?(Hash)

    Array(filter["and"]).each do |chip|
      next unless chip.is_a?(Hash) && chip["field"] == "attention"
      return chip["value"].to_s
    end
    nil
  end

  # Look up a built-in folder by its attention-preset value.
  # `SmartFolder.find_builtin_by_attention("pinned")` is cleaner than
  # walking the AST manually in specs and view helpers.
  def self.find_builtin_by_attention(preset)
    builtins.find { |folder| folder.attention_preset == preset }
  end

  def builtin_key
    return nil unless builtin?
    self.class.builtins_by_subject.fetch(subject_type, []).find { |d| d[:name] == name }&.fetch(:key)&.to_s
  end

  private

  def seed_defaults
    self.filter ||= {}
    self.subject_type ||= "job"
  end

  def builtin_owner_and_user_defined_owner
    if builtin? && user_id.present?
      errors.add(:user, "must be blank for built-in smart folders")
    elsif user_defined? && user_id.blank?
      errors.add(:user, "must be present for user-defined smart folders")
    end
  end
end
