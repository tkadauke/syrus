class Coworkers::Coworker < Syrus::Host::Record
  # Opts in as an exact-agent permission rule subject (see Permissions::RuleDraft).
  def self.permission_agent_subject? = true
  self.table_name = "coworkers"
  include Syrus::Host::Mentionable
  include Syrus::Host::PluginDataCleanup

  STATES = %w[active paused archived].freeze
  AVATAR_KEYS = %w[comet orbit prism sprout wave spark].freeze
  AVATAR_MAX_BYTES = 5.megabytes

  belongs_to :owner_user, class_name: "User"
  has_one :handle_record, as: :owner, class_name: "Handle"
  has_many :grants, class_name: "Coworkers::Grant", dependent: :destroy, inverse_of: :coworker
  has_many :coworker_chats, class_name: "Coworkers::Chat", dependent: :nullify, inverse_of: :coworker
  has_many :chats, through: :coworker_chats, source: :chat_session
  has_many :chat_agents, class_name: "Coworkers::ChatAgent", dependent: :destroy, inverse_of: :coworker
  has_many :review_contexts, class_name: "Coworkers::ReviewContext", dependent: :destroy, inverse_of: :coworker
  has_many :job_autonomy_shadow_decisions, class_name: "Coworkers::JobAutonomyShadowDecision", dependent: :destroy, inverse_of: :coworker
  has_one :environment, class_name: "Coworkers::Environment", dependent: :destroy, inverse_of: :coworker
  has_many :received_chat_shares, as: :target, class_name: "ChatShare", dependent: :destroy
  has_one_attached :avatar, dependent: :purge

  normalizes :handle, with: ->(value) { Syrus::Host::Handles.normalize(value) }

  validates :name, :workspace_repo, presence: true
  validates :handle, presence: true, format: { with: Syrus::Host::Handles::FORMAT }, uniqueness: { case_sensitive: false }
  validates :state, inclusion: { in: STATES }
  validates :chat_effort, inclusion: { in: Syrus::Host::ChatSessions.effort_levels }, allow_nil: true
  validates :accent_hex, format: { with: Syrus::Host::ColorPalette::HEX_PATTERN }
  validates :avatar_key, inclusion: { in: AVATAR_KEYS }, allow_nil: true
  validate :avatar_is_image

  before_validation :assign_default_color, if: -> { accent_hex.blank? && handle.present? }
  before_update :rename_handle!, if: :will_save_change_to_handle?
  after_create :claim_handle!
  after_update_commit :reconcile_environment_after_activation, if: -> { saved_change_to_state? && state == "active" }
  after_update_commit :suspend_environment_after_pause, if: -> { saved_change_to_state? && state == "paused" }
  after_update_commit :disable_environment_after_archive, if: -> { saved_change_to_state? && state == "archived" }
  before_destroy :preserve_environment_audit_history, prepend: true
  after_destroy :retire_handle!

  def display_name = name
  def handle = self[:handle]
  def subtitle = role_summary
  def kind = "coworker"
  def accent_hex = self[:accent_hex]
  def agentic? = true
  def delegates_chat_turn?(chat) = Coworkers::ChatAgent.exists?(coworker_id: id, chat_session_id: chat.id)
  def avatar_url = avatar.attached? ? Rails.application.routes.url_helpers.rails_blob_path(avatar, only_path: true) : nil
  def avatar_key = self[:avatar_key]
  def addressable_in?(chat)
    Coworkers::Chat.exists?(coworker_id: id, chat_session_id: chat.id) ||
      Coworkers::ChatAgent.exists?(coworker_id: id, chat_session_id: chat.id)
  end
  def schedules = ScheduledTasks::Task.where(coworker_id: id)
  def chat_configuration = attributes.symbolize_keys.slice(:chat_provider, :chat_model, :chat_effort).compact

  def workspace_repository
    match = workspace_repo.match(%r{github\.com[:/]([^/]+)/([^/]+?)(?:\.git)?\z}i)
    return unless match

    Syrus::Host::Repositories.where("LOWER(owner) = ? AND LOWER(name) = ?", match[1].downcase, match[2].downcase).first
  end

  # Coworker chat reads are capability-gated and resource-scoped: native
  # coworker sessions plus chats explicitly shared with this coworker.
  def readable_chat_session_ids
    Syrus::Host::ChatSessions.active.where(id: chats.select(:id)).or(
      Syrus::Host::ChatSessions.active.where(id: received_chat_shares.select(:chat_session_id))
    ).distinct.ids
  end

  def chat_listing_default_scope = name

  def resolve_chat_listing_scope(scope)
    targets = self.class.where(owner_user_id: owner_user_id).where("LOWER(name) = ?", scope.to_s.downcase).limit(2).to_a
    return unless targets.one?

    target = targets.first
    chat_session_ids = target.coworker_chats.where.not(role: "mention").pluck(:chat_session_id)
    # A coworker's own scope also holds the chats its owner explicitly shared
    # with it. Another coworker's scope never does: a grant for that scope
    # must not reach the owner's chats shared there.
    chat_session_ids |= received_chat_shares.pluck(:chat_session_id) if target == self

    { name: target.name, chat_session_ids:, permission_scope: "coworker:#{target.id}" }
  end

  # The generic permission gate runs before the tool. Own-chat reads need no
  # cross-boundary grant; global and other-coworker reads retain the normal
  # confidential-read decision and can be covered by a durable permission rule.
  def authorizes_own_chat_read?(tool_name, arguments)
    own_chat_authorizers.fetch(tool_name.to_s, ->(_arguments) { false }).call(arguments)
  end

  # Listing and transcript reads share one permission operation. Project both
  # tool shapes onto the same named scope so a durable rule for one coworker
  # cannot authorize global chats or a different coworker.
  def permission_arguments_for(tool_name, arguments)
    permission_arguments_for_batch([ [ tool_name, arguments ] ]).first
  end

  # Grouped approvals may contain many pages for the same named target.
  # Resolve names and transcript ownership once for this snapshot only.
  def permission_arguments_for_batch(calls)
    resolvers = {
      "list_chats" => method(:listing_permission_scopes),
      "read_chat_messages" => method(:transcript_permission_scopes)
    }
    projected = calls.map(&:last)
    calls.each_index.group_by { |i| calls[i].first.to_s }.each do |tool, indices|
      resolver = resolvers[tool]
      next unless resolver

      scopes = resolver.call(projected.values_at(*indices))
      indices.zip(scopes).each { |i, scope| projected[i] = projected[i].merge(chat_scope: scope) }
    end
    projected
  end

  def listed_chats = coworker_chats.reject(&:mention?)

  def permission_rules = Coworkers::PermissionRules.new(self)
  def job_autonomy = Coworkers::JobAutonomy.new(self)
  def record_job_autonomy!(authorization:, job:)
    Permissions::CoworkerAudit.record!(
      "coworker_job_autonomy_action", owner: owner_user, coworker: self,
      permission_rule_id: authorization.fetch("rule_id"), job_id: job.id,
      repository_id: job.repository_id, autonomous_action: authorization.fetch("tool_name"),
      evidence: authorization.fetch("evidence", {}), guardrail_outcomes: authorization.fetch("guardrail_outcomes", {})
    )
  end
  def release_job_autonomy_reservation!(authorization:)
    reservation_id = authorization.dig("evidence", "reservation_id")
    return unless reservation_id

    Permissions::CoworkerAudit.record!(
      "coworker_job_autonomy_reservation_released", owner: owner_user, coworker: self,
      reservation_id:, repository_id: authorization.fetch("repository_id"),
      autonomous_action: authorization.fetch("tool_name")
    )
  end
  def record_job_autonomy_shadow!(authorization:, pending_action:)
    job_autonomy_shadow_decisions.create!(
      permission_rule_id: authorization.fetch("rule_id"), repository_id: authorization.fetch("repository_id"),
      job_id: authorization["job_id"], chat_pending_action: pending_action,
      action: authorization.fetch("tool_name"), predicted_decision: authorization.fetch("predicted_decision"),
      evidence: authorization.fetch("evidence"), guardrail_outcomes: authorization.fetch("guardrail_outcomes")
    )
  end
  def prepare_review_context!(run:, evidence:, criteria:) = Coworkers::ReviewMemoryLifecycle.prepare!(coworker: self, run:, evidence:, criteria:)
  def review_context_prompt(context) = Coworkers::ReviewMemoryLifecycle.prompt_section(context)
  def review_context_for(run) = Coworkers::ReviewContext.find_by(run:, coworker: self)
  def review_context_manifest(run) = review_context_for(run)&.manifest
  def review_evidence_links(run:, user:)
    return unless user.admin? || owner_user_id == user.id

    {
      "journal" => "/api/v1/app/coworkers/#{id}/review_journal/#{run.id}",
      "restricted_context" => "/api/v1/app/coworkers/#{id}/review_contexts/#{run.id}"
    }
  end
  def update_review_memory!(run:, path:, content:) = Coworkers::ReviewMemoryLifecycle.update!(coworker: self, run:, path:, content:)
  def finalize_review_memory!(run:, key_learning:, verdict:)
    Coworkers::ReviewMemoryLifecycle.persist!(coworker: self, run:, key_learning:, verdict:)
  rescue Coworkers::ReviewMemoryLifecycle::PersistenceError
    raise Syrus::Host::AdversarialReviewStep::MemoryPersistenceFailed.new("coworker review memory was not persisted",
      evidence: { review_evidence_id: run.review_evidence&.id, persistence_state: "failed" })
  end

  private

  def own_chat_authorizers
    {
      "list_chats" => ->(arguments) {
        requested = (arguments[:scope] || arguments["scope"]).to_s.strip
        requested.blank? || requested.casecmp?(name)
      },
      "read_chat_messages" => ->(arguments) {
        chat_session_id = arguments[:chat_session_id] || arguments["chat_session_id"]
        coworker_chats.exists?(chat_session_id:) || received_chat_shares.exists?(chat_session_id:)
      }
    }
  end

  def listing_permission_scopes(calls)
    names = calls.map { |args| (args[:scope] || args["scope"]).to_s.strip.downcase }
    requested = names.uniq - [ "", "global" ]
    targets = self.class.where(owner_user_id:).where("LOWER(name) IN (?)", requested)
      .pluck(:name, :id).group_by { |name, _| name.downcase } if requested.any?
    names.map do |name|
      next "global" if name.empty? || name == "global"

      matches = targets[name]
      matches&.one? ? "coworker:#{matches.first.last}" : "unresolved:#{name}"
    end
  end

  def transcript_permission_scopes(calls)
    ids = calls.map { |args| args[:chat_session_id] || args["chat_session_id"] }
    targets = self.class.where(owner_user_id:).joins(:coworker_chats)
      .where(coworker_chats: { chat_session_id: ids.uniq }).where.not(coworker_chats: { role: "mention" })
      .pluck("coworker_chats.chat_session_id", "coworkers.id").to_h
    ids.map { |id| targets[id.to_i] ? "coworker:#{targets[id.to_i]}" : "global" }
  end

  def assign_default_color
    used = self.class.where(owner_user_id: owner_user_id).where.not(id: id).pluck(:accent_hex)
    self.accent_hex = Syrus::Host::ColorPalette.next_default_color(used) || Syrus::Host::ColorPalette.default_agent_order.first
  end
  def claim_handle! = Syrus::Host::Handles.claim!(handle: handle, owner: self)
  def rename_handle! = Syrus::Host::Handles.rename!(owner: self, handle: handle)
  def retire_handle! = Syrus::Host::Handles.retire!(owner: self)

  def reconcile_environment_after_activation = (Coworkers::EnvironmentReconcileJob.perform_later if environment)
  def suspend_environment_after_pause = (Coworkers::EnvironmentLifecycle.new(environment).suspend!(actor: "coworker_pause") if environment)
  def disable_environment_after_archive = (Coworkers::EnvironmentLifecycle.new(environment).disable!(actor: "coworker_archive") if environment)

  def preserve_environment_audit_history
    Coworkers::EnvironmentLifecycle.new(environment).prepare_removal!(actor: "coworker_removal") if environment
  end

  def avatar_is_image
    return unless avatar.attached?

    errors.add(:avatar, "must be an image") unless avatar.blob.content_type.to_s.start_with?("image/")
    errors.add(:avatar, "must be smaller than 5 MB") if avatar.blob.byte_size > AVATAR_MAX_BYTES
  end
end
