class User < ApplicationRecord
  has_many :provider_probes, dependent: :delete_all
  has_many :live_activities, dependent: :destroy
  include HasAgentQuestionPolicy
  # The User ranks first in the row-lock order (NY40); its dependents'
  # destroy cascades lock their subtrees, so the User row comes before them.
  before_destroy(prepend: true) { self.class.lock.where(id: id).to_a }
  before_destroy(prepend: true) { throw(:abort) unless MemoryOffboarding.deletion_allowed?(self) }


  after_commit -> { App::DashboardChromeCache.invalidate_user!(id) }, if: :dashboard_chrome_cache_relevant_change?
  has_many :approval_provider_delegations, foreign_key: :owner_user_id, dependent: :destroy
  include AutoApproveModes
  include PluginDataCleanup
  include ValidatesAgentProvider
  include Mentionable

  has_secure_password
  has_many :sessions, dependent: :destroy
  has_many :mcp_bridge_tokens, dependent: :destroy
  has_many :repositories, dependent: :destroy
  has_many :repository_memberships, dependent: :destroy
  has_many :team_memberships, dependent: :destroy
  has_many :teams, through: :team_memberships
  has_many :installations, dependent: :destroy
  has_many :epics, dependent: :destroy
  has_many :owned_epics, class_name: "Epic", foreign_key: :owner_id, dependent: :nullify, inverse_of: :owner
  has_many :jobs, dependent: :destroy
  has_many :run_resource_summaries, dependent: :destroy
  has_many :dashboard_owned_epics, class_name: "Epic", foreign_key: :owner_user_id, dependent: :nullify, inverse_of: :owner_user
  has_many :owned_jobs, class_name: "Job", foreign_key: :owner_user_id, dependent: :nullify, inverse_of: :owner_user
  has_many :workflows, through: :jobs
  has_many :workflow_outcome_overrides, as: :actor, dependent: :restrict_with_error
  has_many :job_pins, dependent: :destroy
  has_many :pinned_jobs, through: :job_pins, source: :job
  has_many :diff_review_comments, dependent: :destroy
  has_many :notifications, dependent: :destroy
  has_many :mobile_devices, dependent: :destroy
  has_many :smart_folders, dependent: :destroy
  has_many :tags, dependent: :destroy
  has_many :cognitive_engagement_events, dependent: :destroy
  has_many :ui_engagement_samples, dependent: :delete_all
  has_many :chat_sessions
  has_many :chat_participants, dependent: :destroy
  has_many :received_chat_shares, as: :target, class_name: "ChatShare", dependent: :destroy
  has_many :created_chat_shares, class_name: "ChatShare", foreign_key: :shared_by_user_id, dependent: :destroy
  has_many :documents, as: :attachable, dependent: :destroy
  has_many :chat_pending_actions, dependent: :destroy
  has_many :invitations, foreign_key: :invited_by_id, dependent: :nullify
  has_many :passkeys, dependent: :destroy
  has_many :sign_in_identities, dependent: :destroy
  has_many :platform_identities, dependent: :destroy
  has_many :provider_accounts, dependent: :destroy
  has_one :provider_reservation_lock, dependent: :delete
  has_one :handle_record, as: :owner, class_name: "Handle", dependent: :destroy
  belongs_to :color_theme, class_name: "Theme", optional: true

  after_update_commit :wake_default_provider_work_after_agent_provider_change, if: :saved_change_to_agent_provider?
  after_save :sync_legacy_provider_accounts, if: :saved_legacy_provider_credentials?

  DEFAULT_PROVIDER_AVAILABILITY_PAUSE_THRESHOLD_PERCENT = 10
  CODEX_AUTH_MODES = %w[ api_key chatgpt_login ].freeze
  THEMES = %w[ light dark system ].freeze
  ROLES = %w[ developer product_owner ].freeze
  LOCALES = %w[ en de la ].freeze
  TIME_ZONE_MODES = %w[ automatic manual ].freeze
  EMAIL_LOCAL_PART_SEPARATORS = /[._+-]+/
  # Mirrors Job::SEARCH_TEXT_COLUMNS / Job.search's MySQL FULLTEXT vs.
  # cross-DB LIKE fallback (see AddSearchFulltextIndexToUsers).
  SEARCH_TEXT_COLUMNS = %w[email_address name first_name last_name github_handle].freeze
  CLEARABLE_CREDENTIALS = {
    "github_token" => "GitHub token",
    "claude_oauth_token" => "Claude OAuth token",
    "codex_api_key" => "Codex API key",
    "codex_auth_json" => "Codex ChatGPT auth.json",
    "gemini_api_key" => "Gemini API key",
    "muse_api_key" => "Muse API key"
  }.freeze
  # Compatibility boundary for the singular credential rollout. Delete these
  # columns and this list after callers consume ProviderAccount payloads.
  LEGACY_PROVIDER_CREDENTIALS = %w[
    claude_oauth_token codex_api_key codex_auth_json codex_auth_mode gemini_api_key muse_api_key
  ].freeze
  DASHBOARD_PREFERENCES_DEFAULTS = {
    "last_subject" => "epic",
    "last_view" => "list",
    "last_ownership_scope" => "team",
    "epics" => {
      "last_view" => "list",
      "last_smart_folder_id" => nil,
      "sort_column" => "updated_at",
      "sort_direction" => "desc",
      "folder_prefs" => {},
      "ownership_scope" => "team",
      "visible_columns" => %w[epic state repository updated],
      "kanban_lanes" => %w[backlog ready in_progress done]
    },
    "jobs" => {
      "last_view" => "list",
      "last_smart_folder_id" => nil,
      "sort_column" => "created_at",
      "sort_direction" => "desc",
      "folder_prefs" => {},
      "ownership_scope" => "team",
      "visible_columns" => %w[checkbox issue state repository latest workflows_count started],
      "kanban_lanes" => %w[backlog queued running landing]
    },
    "workflows" => {
      "last_view" => "list",
      "last_smart_folder_id" => nil,
      "sort_column" => "started_at",
      "sort_direction" => "desc",
      "folder_prefs" => {},
      "ownership_scope" => "mine",
      "visible_columns" => %w[workflow job trigger state started finished agent],
      "kanban_lanes" => %w[queued running done]
    },
    "design_docs" => {
      "visible_columns" => %w[
        title state repository owner collaborators comments latest_version updated_at actions
      ]
    }
  }.freeze
  DASHBOARD_KANBAN_LANES = {
    "epics" => %w[backlog ready in_progress done],
    "jobs" => %w[backlog blocked queued running succeeded landing failed],
    "workflows" => %w[queued running done succeeded failed]
  }.freeze
  DASHBOARD_REQUIRED_COLUMNS = {
    "epics" => %w[epic],
    "jobs" => %w[checkbox issue],
    "workflows" => %w[workflow job],
    "design_docs" => %w[title]
  }.freeze
  DASHBOARD_OPTIONAL_COLUMNS = {
    "epics" => %w[
      state owner repository updated number auto_approve_mode child_job_count
      open_child_count blocked_child_count child_progress_percent dependency_count
      created_at updated_at done_at archived_at
    ],
    "jobs" => %w[
      state repository owner latest deployment workflows_count started priority commits_behind_base
      kind job_type agent_provider closure_reason triaging_reason validity pr_number issue_number
      branch_name claimed_by claimed_at manual_pause_state needs_attention_reason
      created_at updated_at started_at finished_at approved_at
      dependencies_overridden_at last_feedback_addressed_at
      last_seen_comment_at pr_mergeable_checked_at
    ],
    "workflows" => %w[
      trigger trigger_kind state started finished agent agent_provider failure_reason
      created_at updated_at started_at finished_at
    ],
    "design_docs" => %w[
      state repository owner collaborators comments latest_version updated_at actions
    ]
  }.freeze
  DASHBOARD_SORT_COLUMNS = {
    "epic" => %w[
      title state repository updated_at number auto_approve_mode child_job_count
      open_child_count blocked_child_count child_progress_percent dependency_count
    ],
    "job" => %w[
      title state repository landing_queue_position created_at updated_at started_at finished_at approved_at
      priority commits_behind_base kind job_type agent_provider closure_reason triaging_reason validity
      pr_number issue_number branch_name claimed_by claimed_at manual_pause_state needs_attention_reason
      workflows_count
    ],
    "workflow" => %w[
      title state started_at finished_at trigger_kind agent_provider failure_reason
      created_at updated_at
    ]
  }.freeze
  DASHBOARD_SORT_DEFAULTS = {
    "epic" => { "column" => "updated_at", "direction" => "desc" },
    "job" => { "column" => "created_at", "direction" => "desc" },
    "workflow" => { "column" => "started_at", "direction" => "desc" }
  }.freeze
  DASHBOARD_SORT_DIRECTIONS = %w[asc desc].freeze
  NOTIFICATION_PREFERENCES_DEFAULTS = {
    "agent_question_asked" => true,
    "job_failed" => true,
    "job_implemented" => true,
    "pr_comment_addressed" => true,
    "pr_merged" => true,
    "epic_completed" => false,
    "upstream_pr_closed" => true,
    "main_broken" => true,
    "main_inconclusive" => true,
    "main_recovered" => true,
    "external_pr_feedback" => true,
    "chat_feedback_pending" => true,
    "investigation_escalated" => true,
    "chat_mention" => true,
    "approval_request" => true,
    "monitor_incident_opened" => true,
    "monitor_teardown_failed" => true,
    "monitor_investigation_escalated" => true
  }.freeze
  APPROVAL_DELIVERY_DEFAULTS = {
    "enabled" => true,
    "batch_minutes" => 10,
    "quiet_hours_enabled" => false,
    "quiet_hours_start" => "22:00",
    "quiet_hours_end" => "07:00",
    "time_zone" => "UTC"
  }.freeze
  DASHBOARD_VIEWS = %w[list kanban dependencies].freeze
  # Deliberately not an `enum :global_role` — that macro validates the
  # underlying column's SQL type at model-schema-load time, which blows up
  # any older migration that references `User` while replaying migrations
  # from an empty database (the column doesn't exist yet at that point in
  # history). Plain validation + a scope gets the same behavior lazily.
  GLOBAL_ROLES = %w[ admin user ].freeze

  enum :role, { developer: "developer", product_owner: "product_owner" }

  validates :time_zone, presence: true, inclusion: { in: ->(_) { TZInfo::Timezone.all_identifiers } }
  validates :time_zone_mode, inclusion: { in: TIME_ZONE_MODES }

  def report_browser_time_zone!(browser_time_zone)
    self.class.validate_time_zone!(browser_time_zone)
    update!(time_zone: browser_time_zone) if time_zone_mode == "automatic" && time_zone != browser_time_zone
    self
  end

  def self.validate_time_zone!(value)
    Syrus::ServerTimeZone.validate!(value, variable: "time_zone")
  end

  scope :admin, -> { where(global_role: "admin") }

  BOOTSTRAP_ADMIN_LOCK_NAME = "first_user_admin_promotion".freeze

  encrypts :claude_oauth_token
  encrypts :codex_api_key
  encrypts :codex_auth_json
  encrypts :gemini_api_key
  encrypts :muse_api_key
  encrypts :github_token
  # Personal API tokens live in `api_tokens` (named and individually
  # revocable). The legacy single-token column is no longer read or written.
  self.ignored_columns += %w[api_token]
  has_many :api_tokens, dependent: :destroy
  after_save :persist_pending_default_api_token

  # Muse stores its credentials in a JSON document (the ai.meta.dev.credentials
  # macOS Keychain entry) carrying both the API key and an OAuth access token.
  # That whole document is what an operator recovering a lost subscription key
  # has in hand, so accept it and keep only the key -- the access token has no
  # use here, and pasting the document verbatim is otherwise saved as the key
  # and rejected by Meta at the first call.
  normalizes :muse_api_key, with: ->(value) { User.muse_api_key_from(value) }

  normalizes :email_address, with: ->(e) { e.strip.downcase }
  normalizes :github_handle, with: ->(h) { h.to_s.delete_prefix("@").strip.presence }

  def begin_memory_offboarding! = MemoryOffboarding.prepare!(self)

  # Start capability-declared memory purges before Active Record opens the
  # destroy transaction. Creating the operation from a before_destroy callback
  # would roll it back when that callback aborts the first destroy attempt.
  def destroy
    return super unless persisted?
    return false unless begin_memory_offboarding!

    super
  end

  # Accepts either a bare Muse API key or the JSON credential document, and
  # answers the key either way. Anything unparseable is returned untouched so a
  # malformed paste surfaces as a credential-probe failure the operator can read,
  # rather than being silently blanked here.
  def self.muse_api_key_from(value)
    text = value.to_s.strip
    return text unless text.start_with?("{")

    key = JSON.parse(text)["api_key"]
    key.is_a?(String) && key.strip.present? ? key.strip : text
  rescue JSON::ParserError
    text
  end
  normalizes :avatar_url, with: ->(value) { value.to_s.strip.presence }
  normalizes :first_name, :last_name, :profile_location, :profile_company, :profile_website,
             with: ->(value) { value.to_s.strip.presence }
  normalizes :profile_bio, with: ->(value) { value.to_s.strip.presence }
  normalizes :chat_provider, with: ->(value) { value.to_s.strip.presence }

  # Per-user ceiling on `claude --max-turns`. The agent is given this
  # many tool-use turns before the run terminates with
  # error_max_turns. The previous global default of 50 was too low for
  # non-trivial issues — operators saw runs hit the cap mid-task. 200
  # covers the long tail; runaway loops still terminate eventually.
  #
  # Special-case: 0 means "no cap" (don't pass `--max-turns` at all).
  # AgentInvocation::DEFAULT_TIMEOUT_SECONDS still bounds the run, so a
  # genuinely-stuck agent doesn't run forever even with no turn cap.
  AGENT_MAX_TURNS_RANGE = (0..1000)

  # How many chats are shown per repository group (and the "General" group)
  # in the recent-chats sidebar before a "Show more" toggle appears.
  RECENT_CHATS_GROUP_SIZE_RANGE = (1..50)

  validates :agent_max_turns,
            presence: true,
            numericality: { only_integer: true, in: AGENT_MAX_TURNS_RANGE }
  validates :recent_chats_group_size,
            presence: true,
            numericality: { only_integer: true, in: RECENT_CHATS_GROUP_SIZE_RANGE }
  validates_agent_provider
  validates :chat_provider, inclusion: { in: -> { User.chat_providers } }, allow_nil: true
  validates :theme, presence: true, inclusion: { in: THEMES }
  validates :locale, presence: true, inclusion: { in: LOCALES }
  validates :global_role, presence: true, inclusion: { in: GLOBAL_ROLES }
  validates :first_name, :last_name, length: { maximum: 80 }
  validates :email_address,
            presence: true,
            uniqueness: true,
            format: { with: URI::MailTo::EMAIL_REGEXP }
  validates :github_handle, length: { maximum: 100 }
  validates :profile_bio, length: { maximum: 1000 }
  validates :avatar_url, length: { maximum: 500 }
  validates :codex_auth_mode, presence: true, inclusion: { in: CODEX_AUTH_MODES }
  validates :epic_reopen_window,
            presence: true,
            numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :profile_location, :profile_company, length: { maximum: 100 }
  validates :profile_website, length: { maximum: 255 }
  validate :provider_availability_pause_thresholds_valid
  validate :handle_registry_entry_present, on: :update
  after_initialize :seed_notification_preferences
  after_initialize :seed_ui_preferences
  after_initialize :seed_locale
  before_create :promote_first_user_to_admin
  before_create :generate_webauthn_id
  before_create :seed_default_color_theme
  after_create :claim_initial_handle
  after_create :publish_user_created_event

  def handle
    handle_record&.handle
  end

  # Keep the current user's participant row joined because chat listing uses
  # its hidden/read timestamps. A share has no participant row, so its values
  # naturally remain NULL and the chat is visible and unread until opened.
  def accessible_chat_sessions
    quoted_id = self.class.connection.quote(id)
    ChatSession
      .joins(<<~SQL.squish)
        LEFT JOIN chat_participants
          ON chat_participants.chat_session_id = chat_sessions.id
          AND chat_participants.user_id = #{quoted_id}
      SQL
      .where(<<~SQL.squish)
        chat_sessions.user_id = #{quoted_id} OR
        chat_participants.id IS NOT NULL OR EXISTS (
          SELECT 1 FROM chat_shares
          WHERE chat_shares.chat_session_id = chat_sessions.id
            AND chat_shares.target_type = 'User'
            AND chat_shares.target_id = #{quoted_id}
        )
      SQL
  end

  def kind = "human"
  def subtitle = role.presence || profile_company
  def avatar_url = self[:avatar_url]
  def accent_hex = nil
  def addressable_in?(chat)
    participants = chat.association(:chat_participants)
    return participants.target.any? { |participant| participant.user_id == id } if participants.loaded?
    chat.chat_participants.exists?(user_id: id)
  end
  def admin?
    unless has_attribute?(:global_role)
      return self.class.where(id: id).pick(:global_role) == "admin" if persisted?

      return false
    end

    global_role == "admin"
  end

  def display_name
    profile_name.presence || name.presence || guessed_display_name.presence || email_address
  end

  def profile_name
    [ first_name, last_name ].compact_blank.join(" ").presence
  end

  def full_name
    profile_name.to_s
  end

  def team_display_name
    profile_name.presence || name.presence ||
      (github_handle.present? ? "@#{github_handle}" : nil) ||
      guessed_display_name.presence || "User ##{id}"
  end

  # Signup only collects an email address, so a fresh account has no name
  # to show until the operator fills in their profile. Rather than surface
  # the raw email address or an anonymous "User #N", take a best-effort
  # guess at a human name from the email's local part: a separator
  # ("first.last@", "first_last@") is treated as a first/last name split;
  # without one ("mkadauke@") there's no reliable way to tell where a name
  # would start or end, so the local part is shown as-is.
  def guessed_display_name
    local_part = email_address.to_s.split("@").first.to_s
    return nil if local_part.blank?

    words = local_part.split(EMAIL_LOCAL_PART_SEPARATORS).filter_map { |segment| segment.gsub(/\d+/, "").presence }

    return local_part if words.size < 2

    words.map(&:capitalize).join(" ")
  end

  def dashboard_preferences
    deep_merge_dashboard_preferences(
      DASHBOARD_PREFERENCES_DEFAULTS,
      normalized_dashboard_preferences(read_attribute(:dashboard_preferences))
    )
  end

  def dashboard_preferences=(value)
    write_attribute(:dashboard_preferences, normalized_dashboard_preferences(value).presence)
  end

  def update_dashboard_preferences!(subject: nil, view: nil, ownership_scope: nil, owner_user_id: nil)
    updated = dashboard_preferences
    updated["last_subject"] = normalize_dashboard_preference_subject(subject) if subject.present?
    updated["last_view"] = view.to_s if view.present?
    updated["last_ownership_scope"] = ownership_scope.to_s if ownership_scope.present?
    if owner_user_id.present?
      updated["last_owner_user_id"] = owner_user_id.to_s
    elsif ownership_scope.present? && ownership_scope.to_s != "user"
      updated.delete("last_owner_user_id")
    end

    update!(dashboard_preferences: updated) if updated != dashboard_preferences
  end

  def dashboard_sort(subject)
    subject_key = normalize_dashboard_preference_table(subject)
    normalized_subject = normalize_dashboard_preference_subject(subject)
    preferences = dashboard_preferences.fetch(subject_key)
    column = preferences["sort_column"].to_s.presence_in(DASHBOARD_SORT_COLUMNS.fetch(normalized_subject)) ||
             DASHBOARD_SORT_DEFAULTS.fetch(normalized_subject).fetch("column")
    direction = preferences["sort_direction"].to_s.presence_in(DASHBOARD_SORT_DIRECTIONS) ||
                DASHBOARD_SORT_DEFAULTS.fetch(normalized_subject).fetch("direction")

    return { column: column, direction: direction } if normalized_subject == "job"

    { "column" => column, "direction" => direction }
  end

  def dashboard_visible_columns(subject)
    subject_key = normalize_dashboard_preference_table(subject)
    required_columns = DASHBOARD_REQUIRED_COLUMNS.fetch(subject_key)
    columns = Array(dashboard_preferences.fetch(subject_key)["visible_columns"]).map(&:to_s)
    required_columns = %w[title] if subject_key == "jobs" && columns.include?("title")
    required_columns = %w[title job] if subject_key == "workflows"

    (required_columns + columns).uniq
  end

  def dashboard_visible_kanban_lanes(subject)
    subject_key = normalize_dashboard_preference_table(subject)
    known_lanes = DASHBOARD_KANBAN_LANES.fetch(subject_key)
    lanes = Array(dashboard_preferences.fetch(subject_key)["kanban_lanes"]).map(&:to_s).reject(&:blank?)
    selected_lanes = lanes.select { |lane| known_lanes.include?(lane) }

    selected_lanes.presence || dashboard_default_kanban_lanes_for(subject_key)
  end

  def ui_preferences
    read_attribute(:ui_preferences) || {}
  end

  def seen_tours
    ui_preferences.fetch("seen_tours", [])
  end

  def mark_tour_seen(tour_id)
    updated = (seen_tours + [ tour_id.to_s ]).uniq
    update!(ui_preferences: ui_preferences.merge("seen_tours" => updated))
  end

  def reset_tours!
    update!(ui_preferences: ui_preferences.merge("seen_tours" => []))
  end

  # Item IDs (core nav IDs like "dashboard", or plugin-provided sidebar_page
  # IDs like "spending.dashboard") in the operator's chosen primary sidebar
  # nav order. Any current nav item whose ID is absent from this list is
  # appended at the end by the frontend (see sidebarNav.tsx#applySidebarNavOrder)
  # rather than being dropped or randomly placed.
  def sidebar_nav_order
    Array(ui_preferences["sidebar_nav_order"]).map(&:to_s)
  end

  def update_sidebar_nav_order!(order)
    update!(ui_preferences: ui_preferences.merge("sidebar_nav_order" => Array(order).map(&:to_s).uniq))
  end

  # Item IDs hidden from the primary sidebar. A hidden list (not an enabled
  # list) so newly added plugin pages appear by default. "dashboard" is never
  # hideable.
  def sidebar_nav_hidden
    Array(ui_preferences["sidebar_nav_hidden"]).map(&:to_s).uniq - [ "dashboard" ]
  end

  def update_sidebar_nav_hidden!(hidden)
    update!(ui_preferences: ui_preferences.merge("sidebar_nav_hidden" => Array(hidden).map(&:to_s).uniq - [ "dashboard" ]))
  end

  def mobile_chat_auto_hide_header?
    ActiveModel::Type::Boolean.new.cast(ui_preferences["mobile_chat_auto_hide_header"])
  end

  def mobile_chat_auto_hide_header=(value)
    write_attribute(:ui_preferences, ui_preferences.merge("mobile_chat_auto_hide_header" => ActiveModel::Type::Boolean.new.cast(value)))
  end

  def review_diff_settings
    ReviewDiffSettings.normalize(ui_preferences["review_diff_settings"])
  end

  def update_review_diff_settings!(settings)
    update!(ui_preferences: ui_preferences.merge("review_diff_settings" => ReviewDiffSettings.normalize(review_diff_settings.merge(settings))))
  end

  def permission_hub_mode
    ui_preferences["permission_hub_mode"].to_s.presence_in(%w[simple advanced]) || "simple"
  end

  def update_permission_hub_mode!(mode)
    normalized_mode = mode.to_s.presence_in(%w[simple advanced])
    raise ArgumentError, "invalid permission hub mode" unless normalized_mode

    update!(ui_preferences: ui_preferences.merge("permission_hub_mode" => normalized_mode))
  end

  def notification_preferences
    NOTIFICATION_PREFERENCES_DEFAULTS.merge(normalized_notification_preferences(read_attribute(:notification_preferences)))
  end

  def notification_preferences=(value)
    write_attribute(:notification_preferences, normalized_notification_preferences(value))
  end

  def notification_preference_for(kind)
    kind = kind.to_s
    raise ArgumentError, "Unknown notification kind: #{kind}" unless NOTIFICATION_PREFERENCES_DEFAULTS.key?(kind)

    notification_preferences.fetch(kind)
  end

  def approval_delivery_preferences
    APPROVAL_DELIVERY_DEFAULTS.merge(normalized_approval_delivery_preferences(read_attribute(:approval_delivery_preferences)))
  end

  def approval_delivery_preferences=(value)
    write_attribute(:approval_delivery_preferences, normalized_approval_delivery_preferences(value))
  end

  def update_dashboard_sort!(subject:, column:, direction:)
    subject_key = normalize_dashboard_preference_table(subject)
    normalized_subject = normalize_dashboard_preference_subject(subject)
    column = column.to_s
    direction = direction.to_s

    unless DASHBOARD_SORT_COLUMNS.fetch(normalized_subject).include?(column)
      raise ArgumentError, "Unknown dashboard sort column: #{column}"
    end

    unless DASHBOARD_SORT_DIRECTIONS.include?(direction)
      raise ArgumentError, "Unknown dashboard sort direction: #{direction}"
    end

    updated = dashboard_preferences
    updated[subject_key] = updated.fetch(subject_key).merge(
      "sort_column" => column,
      "sort_direction" => direction
    )

    update!(dashboard_preferences: updated) if updated != dashboard_preferences
  end

  def update_dashboard_folder_preferences!(subject:, smart_folder_id:, view: nil, sort_column: nil, sort_direction: nil)
    subject_key = normalize_dashboard_preference_table(subject)
    normalized_subject = normalize_dashboard_preference_subject(subject)
    folder_key = smart_folder_id.present? ? smart_folder_id.to_s : "null"

    if view.present? && !DASHBOARD_VIEWS.include?(view.to_s)
      raise ArgumentError, "Unknown dashboard view: #{view}"
    end

    if sort_column.present? && !DASHBOARD_SORT_COLUMNS.fetch(normalized_subject).include?(sort_column.to_s)
      raise ArgumentError, "Unknown dashboard sort column: #{sort_column}"
    end

    if sort_direction.present? && !DASHBOARD_SORT_DIRECTIONS.include?(sort_direction.to_s)
      raise ArgumentError, "Unknown dashboard sort direction: #{sort_direction}"
    end

    updated = dashboard_preferences
    existing_subject = updated.fetch(subject_key)
    existing_folder_prefs = existing_subject.fetch("folder_prefs", {})
    slot = existing_folder_prefs.fetch(folder_key, {}).dup

    slot["view"] = view.to_s if view.present?
    if sort_column.present? && sort_direction.present?
      slot["sort_column"] = sort_column.to_s
      slot["sort_direction"] = sort_direction.to_s
    end

    updated[subject_key] = existing_subject.merge(
      "folder_prefs" => existing_folder_prefs.merge(folder_key => slot)
    )

    update!(dashboard_preferences: updated) if updated != dashboard_preferences
  end

  def provider_availability_pause_threshold_for(provider)
    provider = provider.to_s
    value = provider_availability_pause_thresholds.to_h[provider]
    return DEFAULT_PROVIDER_AVAILABILITY_PAUSE_THRESHOLD_PERCENT unless value.present?

    value.to_i
  end

  def provider_availability_pause_enabled?(provider)
    provider_availability_pause_threshold_for(provider).positive?
  end

  def provider_availability_recovered?(provider, remaining_percent:)
    threshold = provider_availability_pause_threshold_for(provider)
    return true if threshold.zero?
    return false if remaining_percent.blank?

    remaining_percent.to_f >= provider_availability_recovery_threshold_for(provider)
  end

  def provider_availability_recovery_threshold_for(provider)
    [ provider_availability_pause_threshold_for(provider) * 2, provider_availability_pause_threshold_for(provider) + 10 ].max.clamp(0, 100)
  end

  def provider_availability_override_for(provider, provider_account: nil)
    provider_availability_overrides.to_h[provider_availability_override_key(provider, provider_account)]
  end

  def provider_availability_overridden?(provider, provider_account: nil, evidence_observed_at: nil)
    override = provider_availability_override_for(provider, provider_account: provider_account)
    return false unless override.is_a?(Hash)

    override_at = parse_provider_availability_time(override["overridden_at"])
    return override_at.present? if evidence_observed_at.blank?

    override_at.present? && override_at >= evidence_observed_at
  end

  def override_provider_availability!(provider, provider_account: nil, by_user: self)
    provider = provider.to_s
    update!(
      provider_availability_overrides: provider_availability_overrides.to_h.merge(
        provider_availability_override_key(provider, provider_account) => {
          "overridden_at" => Time.current.iso8601,
          "overridden_by_user_id" => by_user&.id
        }.compact
      )
    )
    broadcast_provider_availability_change(provider, provider_account)
  end

  def clear_provider_availability_override!(provider, provider_account: nil)
    provider = provider.to_s
    overrides = provider_availability_overrides.to_h
    key = provider_availability_override_key(provider, provider_account)
    return false unless overrides.key?(key)

    overrides.delete(key)
    update!(provider_availability_overrides: overrides.presence)
    broadcast_provider_availability_change(provider, provider_account)
    true
  end

  def provider_availability_override_key(provider, provider_account)
    return provider.to_s if provider_account.nil? || provider_account.default?

    "#{provider}:#{provider_account.public_id}"
  end

  def broadcast_provider_availability_change(provider, provider_account)
    options = { user: self, provider: provider }
    options[:provider_account] = provider_account if provider_account
    App::ProviderAvailability.broadcast_changed(**options)
  end

  def update_dashboard_columns!(subject:, columns:)
    subject_key = normalize_dashboard_preference_table(subject)
    known_columns = dashboard_known_columns(subject_key)
    required_columns = DASHBOARD_REQUIRED_COLUMNS.fetch(subject_key)
    columns = Array(columns).map(&:to_s).reject(&:blank?)
    unknown_columns = columns - known_columns

    if unknown_columns.any?
      raise ArgumentError, "Unknown dashboard columns: #{unknown_columns.to_sentence}"
    end

    updated = dashboard_preferences
    required_columns = %w[title] if subject_key == "jobs" && columns.include?("repository")
    updated[subject_key] = updated.fetch(subject_key).merge(
      "visible_columns" => (required_columns + columns).uniq
    )

    update!(dashboard_preferences: updated) if updated != dashboard_preferences
  end

  def update_dashboard_kanban_lanes!(subject:, lanes:)
    subject_key = normalize_dashboard_preference_table(subject)
    known_lanes = DASHBOARD_KANBAN_LANES.fetch(subject_key)
    lanes = Array(lanes).map(&:to_s).reject(&:blank?)
    unknown_lanes = lanes - known_lanes

    if unknown_lanes.any?
      raise ArgumentError, "Unknown dashboard Kanban lanes: #{unknown_lanes.to_sentence}"
    end

    updated = dashboard_preferences
    updated[subject_key] = updated.fetch(subject_key).merge(
      "kanban_lanes" => lanes.presence || dashboard_default_kanban_lanes_for(subject_key)
    )

    update!(dashboard_preferences: updated) if updated != dashboard_preferences
  end

  def update_dashboard_view!(subject:, view:)
    subject_key = normalize_dashboard_preference_table(subject)
    view = view.to_s

    unless DASHBOARD_VIEWS.include?(view)
      raise ArgumentError, "Unknown dashboard view: #{view}"
    end

    updated = dashboard_preferences
    updated[subject_key] = updated.fetch(subject_key).merge("last_view" => view)

    update!(dashboard_preferences: updated) if updated != dashboard_preferences
  end

  def update_dashboard_smart_folder!(subject:, smart_folder_id:)
    subject_key = normalize_dashboard_preference_table(subject)
    smart_folder_id = smart_folder_id.to_s.presence

    updated = dashboard_preferences
    updated[subject_key] = updated.fetch(subject_key).merge("last_smart_folder_id" => smart_folder_id)

    update!(dashboard_preferences: updated) if updated != dashboard_preferences
  end

  def update_dashboard_ownership!(subject:, scope:, owner_id: nil)
    subject_key = normalize_dashboard_preference_table(subject)
    scope = scope.to_s.presence_in(%w[mine team user]) ||
            DASHBOARD_PREFERENCES_DEFAULTS.fetch(subject_key).fetch("ownership_scope")
    owner_id = Integer(owner_id, exception: false)

    updated = dashboard_preferences
    next_preferences = updated.fetch(subject_key).merge("ownership_scope" => scope)
    if scope == "user"
      next_preferences["owner_id"] = owner_id.to_s if owner_id
    else
      next_preferences.delete("owner_id")
    end
    updated[subject_key] = next_preferences

    update!(dashboard_preferences: updated) if updated != dashboard_preferences
  end

  def self.agent_providers
    Syrus::Plugin::ServiceProvider.providers(:agent_provider).map(&:provider_key)
  end

  def self.search(query)
    query = query.to_s.strip
    return all if query.blank?

    if connection.adapter_name.downcase.include?("mysql")
      where("MATCH(#{SEARCH_TEXT_COLUMNS.join(', ')}) AGAINST (?)", query)
    else
      like = "%#{sanitize_sql_like(query)}%"
      conditions = SEARCH_TEXT_COLUMNS.map { |column| "#{column} LIKE ? ESCAPE #{like_escape_sql}" }
      where(conditions.join(" OR "), *([ like ] * conditions.size))
    end
  end

  def configured_agent_providers
    User.agent_providers.select { |provider| agent_provider_configured?(provider) }
  end

  def default_provider_account(provider = agent_provider)
    if provider_accounts.loaded?
      return provider_accounts.target
        .select { |account| account.enabled? && account.provider_key == provider }
        .min_by { |account| [ account.position, account.id ] }
    end

    provider_accounts.enabled.where(provider_key: provider).in_position_order.first
  end

  def enabled_provider_accounts(provider = nil)
    accounts = provider_accounts.enabled
    accounts = accounts.where(provider_key: provider) if provider.present?
    accounts.order(:provider_key, :position, :id)
  end

  def self.chat_providers
    ChatProviders.provider_keys
  end

  def alternate_configured_agent_providers
    configured_agent_providers - [ agent_provider ]
  end

  def effective_chat_provider
    chat_provider.presence || agent_provider.presence || "claude"
  end

  def wake_default_provider_work_after_agent_provider_change
    previous_provider, current_provider = saved_change_to_agent_provider
    DefaultProviderChangeWakeup.call(
      user: self,
      previous_provider: previous_provider,
      current_provider: current_provider
    )
  end

  # Onboarding finishes when the operator's first Epic lands (all its child
  # Jobs merged → Epic `done`). This is the single source of truth for the
  # first-run setup surfaces and the Setup nav tab.
  def first_run_setup_complete?
    first_epic_landed?
  end

  # "Landed" means the Epic reached `done` at some point — including Epics
  # that were archived afterwards (`done_at` persists across archiving) and
  # Epics the user owns (claimed / assigned) without having created them.
  # An Epic archived straight from backlog/ready never landed and does not
  # count, so genuinely fresh instances still see the Setup flow.
  def first_epic_landed?
    Epic.where("user_id = :id OR owner_id = :id OR owner_user_id = :id", id: id)
        .where("state = 'done' OR done_at IS NOT NULL")
        .exists?
  end

  def first_epic_started?
    epics.where(state: %w[ in_progress done ]).exists?
  end

  def first_epic_created?
    epics.exists?
  end

  # The onboarding chat (last step of first-run setup). Used to gate when the
  # other nav tabs are revealed and where the "Syrus" brand link points.
  def onboarding_chat_started?
    onboarding_chat.present?
  end

  def onboarding_chat
    chat_sessions.where(onboarding: true).order(:created_at, :id).first
  end

  def chat_available?
    chat_provider_configured?(effective_chat_provider)
  end

  def agent_provider_configured?(provider)
    provider_configured?(provider)
  end

  def chat_provider_configured?(provider)
    provider_configured?(provider)
  end

  # Gemini is not an agent/chat provider — it's the video-understanding
  # service behind walkthrough analysis. Configured = an AI Studio API key
  # is saved (the OAuth/Code-Assist path has no Files API and reusing the
  # gemini-cli OAuth client violates Google's ToS, so keys are the one path).
  def gemini_configured?
    gemini_api_key.present?
  end

  # Generate (and persist) a fresh API token. Returns the
  # plaintext token so the caller can show it to the operator
  # ONCE — it's stored deterministic-encrypted, so the operator
  # who doesn't write it down has to rotate. Crypt-quality random:
  # 32 bytes of urlsafe base64 (~43 chars).
  API_TOKEN_PREFIX = "syrus_".freeze

  # Creates a named token and returns the plaintext, which the caller must
  # show once. Does not affect the user's other tokens.
  def generate_api_token!(name = ApiToken::DEFAULT_NAME)
    plaintext = ApiToken.generate_plaintext
    api_tokens.create!(name: name, token: plaintext)
    plaintext
  end

  # Revokes every active token.
  def revoke_api_token!
    api_tokens.active.find_each(&:revoke!)
  end

  def api_token? = api_tokens.active.exists?

  # Plaintext of the oldest active token, for callers (the desktop app) that
  # reuse an existing token rather than minting another.
  def api_token = api_tokens.active.order(:id).first&.token

  # Convenience for setting the "Default" token: assigning a plaintext
  # replaces it, assigning nil revokes every active token. Applied on save.
  def api_token=(plaintext)
    @pending_default_api_token = plaintext.presence || :revoke
  end

  def persist_pending_default_api_token
    pending = @pending_default_api_token
    return if pending.nil?

    @pending_default_api_token = nil
    api_tokens.active.where(name: ApiToken::DEFAULT_NAME).find_each(&:revoke!)
    revoke_api_token! if pending == :revoke
    api_tokens.create!(name: ApiToken::DEFAULT_NAME, token: pending) unless pending == :revoke
  end
  private :persist_pending_default_api_token

  def clear_credential!(credential)
    credential = credential.to_s
    raise ArgumentError, "Unknown credential: #{credential}" unless CLEARABLE_CREDENTIALS.key?(credential)

    update!(credential => nil)
  end

  # Toggle for the dashboard banner. Set when a GitHub API call
  # returns a permission-class error (403 "Resource not accessible
  # by personal access token", 401, etc.) — so the operator sees a
  # banner pointing at /credentials and polling jobs know to
  # degrade specific endpoints rather than crash. `reason` is the
  # short error string verbatim from Octokit, displayed in the
  # banner so the operator can match against GH docs.
  def mark_gh_api_blocked!(reason)
    return if gh_api_blocked_at && gh_api_blocked_reason == reason  # idempotent — don't bump timestamps for the same recurring error
    update_columns(gh_api_blocked_at: Time.current, gh_api_blocked_reason: reason.to_s[0, 500])
  end

  def clear_gh_api_blocked!
    return unless gh_api_blocked_at
    update_columns(gh_api_blocked_at: nil, gh_api_blocked_reason: nil)
  end

  def gh_api_blocked?
    gh_api_blocked_at.present?
  end

  def github_api_rate_limited?(now: Time.current)
    gh_rate_limit_remaining.to_i <= 0 && gh_rate_limit_reset_at.present? && gh_rate_limit_reset_at > now
  end

  private

  def saved_legacy_provider_credentials?
    (saved_changes.keys & LEGACY_PROVIDER_CREDENTIALS).any?
  end

  def sync_legacy_provider_accounts
    ProviderAccount.sync_legacy_defaults_for!(self)
  end

  def provider_configured?(provider)
    provider_class = AgentProviders.for(provider)
    accounts = enabled_provider_accounts(provider)
    return provider_class.configured_for_user?(self) if accounts.empty?

    accounts.any? { |account| provider_class.configured_for_account?(account, user: self) }
  rescue AgentProviders::ConfigurationError
    false
  end

  def generate_webauthn_id
    self.webauthn_id ||= SecureRandom.urlsafe_base64(32)
  end

  def seed_notification_preferences
    self.notification_preferences = {} if has_attribute?(:notification_preferences) && read_attribute(:notification_preferences).nil?
  end

  def seed_ui_preferences
    write_attribute(:ui_preferences, {}) if has_attribute?(:ui_preferences) && read_attribute(:ui_preferences).nil?
  end

  def seed_locale
    self.locale = "en" if has_attribute?(:locale) && locale.blank?
  end

  # New users default to the seeded Terracotta theme (independent of the
  # light/dark/system `theme` mode column). Falls back to no-op when Themes
  # haven't been seeded yet (e.g. test environments that don't run db/seeds).
  def seed_default_color_theme
    self.color_theme_id ||= Theme.terracotta&.id if has_attribute?(:color_theme_id)
  end

  def normalized_notification_preferences(value)
    return {} unless value.is_a?(Hash)

    value.each_with_object({}) do |(key, preference), hash|
      normalized_key = key.to_s
      next unless NOTIFICATION_PREFERENCES_DEFAULTS.key?(normalized_key)

      hash[normalized_key] = ActiveModel::Type::Boolean.new.cast(preference)
    end
  end

  def normalized_approval_delivery_preferences(value)
    return {} unless value.is_a?(Hash)

    source = value.stringify_keys.slice(*APPROVAL_DELIVERY_DEFAULTS.keys)
    normalized = {}
    normalized["enabled"] = ActiveModel::Type::Boolean.new.cast(source["enabled"]) if source.key?("enabled")
    normalized["quiet_hours_enabled"] = ActiveModel::Type::Boolean.new.cast(source["quiet_hours_enabled"]) if source.key?("quiet_hours_enabled")
    normalized["batch_minutes"] = source["batch_minutes"].to_i.clamp(0, 60) if source.key?("batch_minutes")
    %w[quiet_hours_start quiet_hours_end].each do |key|
      normalized[key] = source[key] if source[key].to_s.match?(/\A(?:[01]\d|2[0-3]):[0-5]\d\z/)
    end
    normalized["time_zone"] = source["time_zone"] if ActiveSupport::TimeZone[source["time_zone"].to_s]
    normalized
  end

  def normalized_dashboard_preferences(value)
    case value
    when Hash
      value.each_with_object({}) do |(key, preference), hash|
        next if preference.blank?

        normalized_key = key.to_s
        if normalized_key == "visible_columns"
          normalized_dashboard_visible_columns(preference).each do |subject, columns|
            hash[subject] = (hash[subject] || {}).merge("visible_columns" => columns)
          end
          next
        end

        if normalized_key == "dashboard_sorts"
          normalized_dashboard_sorts(preference).each do |subject, sort|
            subject_key = normalize_dashboard_preference_table(subject)
            hash[subject_key] = (hash[subject_key] || {}).merge(
              "sort_column" => sort.fetch("column"),
              "sort_direction" => sort.fetch("direction")
            )
          end
          next
        end

        hash[normalized_key] = normalize_dashboard_preference_value(normalized_key, preference)
      end
    else
      {}
    end
  end

  def normalize_dashboard_preference_value(key, preference)
    case key
    when "last_subject"
      normalize_dashboard_preference_subject(preference)
    when "last_view", "last_ownership_scope", "last_owner_user_id"
      preference.to_s
    when "epics", "jobs", "workflows", "design_docs"
      normalize_dashboard_table_preferences(preference)
    else
      preference.to_s
    end
  end

  def normalize_dashboard_table_preferences(preference)
    return {} unless preference.is_a?(Hash)

    preference.each_with_object({}) do |(key, value), hash|
      next if value.blank?

      normalized_key = key.to_s
      hash[normalized_key] = if normalized_key.in?(%w[visible_columns kanban_lanes])
        Array(value).map(&:to_s)
      elsif normalized_key == "folder_prefs"
        normalize_dashboard_folder_preferences(value)
      else
        value.to_s
      end
    end
  end

  def normalize_dashboard_folder_preferences(value)
    return {} unless value.is_a?(Hash)

    value.each_with_object({}) do |(folder_id, preferences), hash|
      next unless preferences.is_a?(Hash)

      slot = {}
      view = preferences["view"] || preferences[:view]
      sort_column = preferences["sort_column"] || preferences[:sort_column]
      sort_direction = preferences["sort_direction"] || preferences[:sort_direction]

      slot["view"] = view.to_s if view.present?
      slot["sort_column"] = sort_column.to_s if sort_column.present?
      slot["sort_direction"] = sort_direction.to_s if sort_direction.present?
      hash[folder_id.to_s] = slot if slot.present?
    end
  end

  def normalized_dashboard_sorts(value)
    return {} unless value.is_a?(Hash)

    value.each_with_object({}) do |(subject, sort), hash|
      normalized_subject = normalize_dashboard_preference_subject(subject)
      next unless DASHBOARD_SORT_COLUMNS.key?(normalized_subject)
      next unless sort.is_a?(Hash)

      column = sort["column"] || sort[:column]
      direction = sort["direction"] || sort[:direction]
      next unless column.to_s.in?(DASHBOARD_SORT_COLUMNS.fetch(normalized_subject))
      next unless direction.to_s.in?(DASHBOARD_SORT_DIRECTIONS)

      hash[normalized_subject] = { "column" => column.to_s, "direction" => direction.to_s }
    end
  end

  def normalize_dashboard_preference_subject(subject)
    subject.to_s.delete_suffix("s")
  end

  def normalize_dashboard_preference_table(subject)
    key = subject.to_s
    key = "#{key}s" unless key.end_with?("s")
    return key if DASHBOARD_PREFERENCES_DEFAULTS.key?(key) && DASHBOARD_PREFERENCES_DEFAULTS.fetch(key).is_a?(Hash)

    raise ArgumentError, "Unknown dashboard subject: #{subject}"
  end

  def dashboard_known_columns(subject_key)
    optional_columns = DASHBOARD_OPTIONAL_COLUMNS.fetch(subject_key)
    required_columns = DASHBOARD_REQUIRED_COLUMNS.fetch(subject_key)

    (required_columns + optional_columns).uniq
  end

  def deep_merge_dashboard_preferences(defaults, preferences)
    defaults.merge(preferences) do |_key, default_value, preference_value|
      if default_value.is_a?(Hash) && preference_value.is_a?(Hash)
        deep_merge_dashboard_preferences(default_value, preference_value)
      else
        preference_value
      end
    end
  end

  def normalize_dashboard_columns_subject(subject)
    subject.to_s.pluralize.presence_in(DASHBOARD_REQUIRED_COLUMNS.keys)
  end

  def dashboard_default_columns_for(subject)
    DASHBOARD_REQUIRED_COLUMNS.fetch(subject) + DASHBOARD_OPTIONAL_COLUMNS.fetch(subject, [])
  end

  def dashboard_default_kanban_lanes_for(subject)
    DASHBOARD_PREFERENCES_DEFAULTS.fetch(subject).fetch("kanban_lanes").dup
  end

  def normalize_dashboard_columns(subject, columns)
    allowed = dashboard_default_columns_for(subject)
    required = DASHBOARD_REQUIRED_COLUMNS.fetch(subject)
    requested = Array(columns).map(&:to_s)

    (required + requested).select { |column| allowed.include?(column) }.uniq
  end

  def normalized_dashboard_visible_columns(value)
    return {} unless value.is_a?(Hash)

    value.each_with_object({}) do |(subject, columns), hash|
      normalized_subject = normalize_dashboard_columns_subject(subject)
      next unless normalized_subject

      hash[normalized_subject] = normalize_dashboard_columns(normalized_subject, columns)
    end
  end

  def promote_first_user_to_admin
    BootstrapLock.fetch!(BOOTSTRAP_ADMIN_LOCK_NAME).with_lock do
      @first_user = !User.exists?
      self.global_role = "admin" if @first_user
    end
  end

  def claim_initial_handle
    HandleRegistry.claim_generated!(owner: self)
    association(:handle_record).reset
  end

  def handle_registry_entry_present
    errors.add(:handle, "is required") unless Handle.exists?(owner: self)
  end

  # A new Syrus installation should start with a useful set of Cron
  # Templates rather than an empty list. Seeded only for the very first
  # user (the installation's bootstrap admin) so later signups don't
  # each accumulate their own copies.
  # The bootstrap admin gets seeded defaults from whichever plugins offer
  # them. Core publishes; it does not know what a cron template is.
  def publish_user_created_event
    Syrus::Events.publish("user.created", user_id: id, first_user: !!@first_user)
  end

  def provider_availability_pause_thresholds_valid
    thresholds = provider_availability_pause_thresholds
    return if thresholds.blank?
    return errors.add(:provider_availability_pause_thresholds, "must be a hash") unless thresholds.is_a?(Hash)

    thresholds.each do |provider, value|
      errors.add(:provider_availability_pause_thresholds, "contains unknown provider #{provider}") unless provider.to_s.in?(User.agent_providers)
      integer = Integer(value, exception: false)
      if integer.nil? || integer < 0 || integer > 100
        errors.add(:provider_availability_pause_thresholds, "must contain percentages between 0 and 100")
      end
    end
  end

  def parse_provider_availability_time(value)
    Time.zone.parse(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  def dashboard_chrome_cache_relevant_change?
    previous_changes.key?("id") || previous_changes.keys.intersect?(%w[dashboard_preferences global_role])
  end
end
