require "set"

class ChatProposal < ApplicationRecord
  include HasProposer
  include NormalizesPlannedExecutionRequirements

  EPIC_ID_TOKEN = /\Aepic:(\d+)\z/

  STATE_ALIASES = {
    "pending" => "proposed",
    "filed" => "confirmed",
    "discarded" => "withdrawn"
  }.freeze

  attribute :state, :string, default: "proposed"
  attribute :dependency_requirements, :json, default: -> { [] }

  after_initialize :default_cross_entity_dependencies
  after_initialize :default_media_ids

  belongs_to :chat_session
  belongs_to :response_chat_session, class_name: "ChatSession", optional: true
  belongs_to :repository, optional: true
  belongs_to :job, optional: true
  belongs_to :epic, optional: true
  belongs_to :chat_goal, optional: true
  belongs_to :target_epic, class_name: "Epic", optional: true
  belongs_to :parent_proposal,
             class_name: "ChatProposal",
             optional: true,
             inverse_of: :child_proposals
  has_many :child_proposals,
           -> { order(:child_position, :created_at, :id) },
           class_name: "ChatProposal",
           foreign_key: :parent_proposal_id,
           inverse_of: :parent_proposal,
           dependent: :nullify

  has_many :dependency_edges,
           class_name: "ChatProposalDependency",
           foreign_key: :proposal_id,
           inverse_of: :proposal,
           dependent: :destroy
  has_many :dependencies, through: :dependency_edges, source: :depends_on

  has_many :dependent_edges,
           class_name: "ChatProposalDependency",
           foreign_key: :depends_on_id,
           inverse_of: :depends_on,
           dependent: :destroy
  has_many :dependents, through: :dependent_edges, source: :proposal

  has_many :messages, class_name: "ChatMessage", foreign_key: :proposal_id, dependent: :nullify
  has_many :message_anchors,
           -> { select(:id, :proposal_id).order(:id) },
           class_name: "ChatMessage",
           foreign_key: :proposal_id
  has_many :unresolved_job_dependencies,
           class_name: "JobDependency",
           foreign_key: :unresolved_chat_proposal_id,
           dependent: :restrict_with_error,
           inverse_of: :unresolved_chat_proposal
  has_many :unresolved_epic_dependencies,
           class_name: "EpicDependency",
           foreign_key: :unresolved_chat_proposal_id,
           dependent: :destroy,
           inverse_of: :unresolved_chat_proposal

  enum :kind, {
    syrus_issue: "syrus_issue",
    github_issue: "github_issue",
    epic: "epic",
    job: "job"
  }, validate: true
  enum :state, {
    proposed: "proposed",
    confirmed: "confirmed",
    rejected: "rejected",
    withdrawn: "withdrawn"
  }, validate: true

  scope :pending, -> { proposed }

  # A filed Epic can be shared more widely than the proposal it waits for.
  def self.visible_dependency_targets(user, chats:)
    # Use the repository recorded at creation. Later chat attachments must
    # never grant access to a proposal with no recorded repository.
    where(chat_session_id: chats.select(:id), repository_id: Repository.accessible_repository_ids_for(user))
  end

  validates :slug, :title, :body, presence: true
  validates :slug, uniqueness: { scope: :chat_session_id }
  validate :unambiguous_epic_slug, if: :epic?
  validates :provider_setting, presence: true, inclusion: { in: ->(_) { Job.provider_settings } }
  validates :priority, presence: true, inclusion: { in: Job::PRIORITIES }
  validates :question_eagerness, inclusion: { in: QuestionEagerness::Base::LEVELS }, allow_nil: true
  validates :question_eagerness_reason, presence: true, if: -> { question_eagerness.present? }
  validates :planned_execution_source, inclusion: { in: PlannedExecutionRequirement::SOURCES }, allow_nil: true
  validate :repository_belongs_to_chat_user
  validate :target_epic_matches_repository
  validate :investigation_excludes_epic
  validate :media_ids_valid_format
  validate :media_ids_belong_to_chat_session

  before_validation :default_repository, on: :create
  before_validation :stamp_goal_provenance, on: :create
  after_update_commit :repair_unresolved_job_dependency_placeholders,
                      if: :repair_unresolved_job_dependency_placeholders?

  def state=(value)
    super(STATE_ALIASES.fetch(value.to_s, value))
  end

  def pending?
    proposed?
  end

  def filed?
    confirmed?
  end

  def discarded?
    withdrawn?
  end

  def resolved?
    confirmed? || rejected? || withdrawn?
  end

  def materialized_record
    job || epic
  end

  # Where a proposal that splices into the middle of an Epic's chain lands:
  # "inserted after JOB-X, before JOB-Y". Before confirmation the downstream
  # Job is the anchor's current successor in the Epic; afterwards it is the
  # Job that follows the inserted Job(s).
  def insertion_json
    return nil if insert_after_job_id.blank?

    anchor = Job.find_by(id: insert_after_job_id)
    downstream = insertion_downstream_job(anchor)
    {
      insert_after_job_id: insert_after_job_id,
      insert_after_slug: anchor&.slug,
      insert_before_job_id: downstream&.id,
      insert_before_slug: downstream&.slug
    }
  end

  def planned_execution_requirement
    PlannedExecutionRequirement.from_stored_record(self)
  end

  def planned_execution_json
    planned_execution_requirement.as_json
  end

  def effective_repository
    repository || chat_session.repository
  end

  def effective_repository_id
    repository_id || chat_session.repository_id
  end

  def self.goal_prompt_snapshot_for(goal)
    return nil unless goal

    {
      "prompt" => goal.prompt,
      "completion_condition" => goal.completion_condition,
      "mode_snapshot" => goal.mode_snapshot || {},
      "approval_policy" => goal.approval_policy,
      "auto_file_proposals" => goal.auto_file_proposals?,
      "auto_submit_jobs" => goal.auto_submit_jobs?
    }
  end

  def epic_bundle?
    epic?
  end

  def direct_job_proposal?
    syrus_issue? || job?
  end

  def initial_job_state_for(user)
    route_to_backlog? ? "backlog" : Job.initial_state_for_creator(user)
  end

  def epic_dependency_tokens
    JSON.parse(epic_depends_on_tokens.presence || "[]")
  rescue JSON::ParserError
    []
  end

  def epic_dependency_slugs
    epic_dependency_tokens.reject { |token| EPIC_ID_TOKEN.match?(token) }
  end

  def epic_prerequisite_ids
    Array(depends_on_epic_ids) | epic_dependency_tokens.filter_map { |token| token[EPIC_ID_TOKEN, 1]&.to_i }
  end

  # A filed Epic can still have its original proposal edge. Only offer
  # that prerequisite once, under its ID, without hiding matching Job slugs.
  def editable_dependency_slugs(cards = dependencies)
    ids = epic_prerequisite_ids
    cards.reject { |card| card.epic? && ids.include?(card.epic_id) }.map(&:slug) | epic_dependency_slugs
  end

  def active_child_proposals
    child_proposals.where.not(state: "rejected")
  end

  def materialized_label
    case materialized_record
    when Job
      job.slug
    when Epic
      epic.slug
    end
  end

  def reset_to_proposed_after_edit!
    update!(state: "proposed", edited_at: Time.current)
  end

  def repair_unresolved_job_dependency_placeholders!
    repair_unresolved_job_dependency_placeholders
  end

  def self.topological_sort(scope)
    proposals = scope.to_a
    ids = proposals.map(&:id).compact
    return proposals if ids.empty?

    position_by_id = ids.each_with_index.to_h
    incoming_counts = ids.to_h { |id| [ id, 0 ] }
    outgoing_by_dependency = Hash.new { |hash, key| hash[key] = [] }

    ChatProposalDependency.where(proposal_id: ids, depends_on_id: ids).pluck(:proposal_id, :depends_on_id).each do |proposal_id, depends_on_id|
      incoming_counts[proposal_id] += 1
      outgoing_by_dependency[depends_on_id] << proposal_id
    end

    queue = ids.select { |id| incoming_counts[id].zero? }
               .sort_by { |id| position_by_id[id] }
    sorted_ids = []

    until queue.empty?
      id = queue.shift
      sorted_ids << id

      outgoing_by_dependency[id].sort_by { |dependent_id| position_by_id[dependent_id] }.each do |dependent_id|
        incoming_counts[dependent_id] -= 1
        next unless incoming_counts[dependent_id].zero?

        insert_at = queue.index { |queued_id| position_by_id[queued_id] > position_by_id[dependent_id] } || queue.length
        queue.insert(insert_at, dependent_id)
      end
    end

    raise ArgumentError, "cycle detected in chat proposals" if sorted_ids.length != ids.length

    records_by_id = proposals.index_by(&:id)
    sorted_ids.map { |id| records_by_id.fetch(id) }
  end

  def self.transitive_upstream_closure(proposals)
    transitive_closure(proposals) do |frontier_ids|
      ids = ChatProposalDependency.where(proposal_id: frontier_ids).pluck(:depends_on_id)
      next ids unless block_given?

      where(id: ids).preload(:chat_session).filter_map { |proposal| proposal.id if yield proposal }
    end
  end

  def self.transitive_downstream_closure(proposals)
    transitive_closure(proposals) do |frontier_ids|
      ChatProposalDependency.where(depends_on_id: frontier_ids).pluck(:proposal_id)
    end
  end

  def self.transitive_closure(proposals)
    starting_ids = proposals.to_a.map(&:id).compact
    seen_ids = Set.new(starting_ids)
    frontier_ids = starting_ids

    until frontier_ids.empty?
      next_ids = yield(frontier_ids).compact - seen_ids.to_a
      next_ids.each { |id| seen_ids << id }
      frontier_ids = next_ids
    end

    Set.new(where(id: seen_ids.to_a).to_a)
  end
  private_class_method :transitive_closure

  private

  def unambiguous_epic_slug
    return unless will_save_change_to_slug? || will_save_change_to_kind?
    return unless EPIC_ID_TOKEN.match?(slug)

    errors.add(:slug, I18n.t("services.proposal_dependencies.reserved_epic_slug", slug: slug))
  end

  def insertion_downstream_job(anchor)
    return nil unless anchor && target_epic_id

    inserted_ids = epic? ? child_proposals.filter_map(&:job_id) : [ job_id ].compact
    scope = JobDependency.joins(:job).where(jobs: { epic_id: target_epic_id })
    scope = inserted_ids.any? ? scope.where(depends_on_job_id: inserted_ids).where.not(job_id: inserted_ids) : scope.where(depends_on_job_id: anchor.id)
    scope.first&.job
  end

  def repair_unresolved_job_dependency_placeholders?
    saved_change_to_state? || saved_change_to_job_id?
  end

  def repair_unresolved_job_dependency_placeholders
    return if proposed? || job_id.blank?

    affected_open_job_ids = Set.new

    unresolved_job_dependencies.pending.includes(:job).find_each do |dependency|
      affected_open_job_ids << dependency.job_id if dependency.job.open?

      dependency.resolve!(depends_on_job: job)
    rescue ActiveRecord::RecordInvalid => e
      Rails.logger.warn(
        "[JobDependency] failed to repair pending proposal dep on #{::App::Presentation.job_slug(dependency.job_id)}: #{e.message}"
      )
    end

    Job.where(id: affected_open_job_ids.to_a).find_each(&:start_pending_workflows_if_dependencies_satisfied!)
  end

  def default_repository
    self.repository ||= chat_session&.repository
  end

  def stamp_goal_provenance
    return if goal_prompt_snapshot.present?

    goal = chat_goal
    return unless goal

    self.chat_goal = goal
    self.goal_prompt_snapshot = self.class.goal_prompt_snapshot_for(goal)
  end

  def default_cross_entity_dependencies
    self.depends_on_epic_ids = [] if has_attribute?(:depends_on_epic_ids) && depends_on_epic_ids.nil?
    self.depends_on_job_ids = [] if has_attribute?(:depends_on_job_ids) && depends_on_job_ids.nil?
    self.dependency_requirements = [] if has_attribute?(:dependency_requirements) && dependency_requirements.nil?
  end

  def default_media_ids
    self.media_ids = [] if has_attribute?(:media_ids) && media_ids.nil?
  end

  def media_ids_valid_format
    return unless media_ids.is_a?(Array)

    media_ids.each do |ref|
      next if ChatMediaRef.valid?(ref)

      errors.add(:media_ids, "contains invalid entry '#{ref}'; must be #{ChatMediaRef.expected_format}")
    end
  end

  def media_ids_belong_to_chat_session
    return unless chat_session && media_ids.is_a?(Array)

    media_ids.each do |ref|
      next unless ChatMediaRef.valid?(ref)

      kind, id = ChatMediaRef.split(ref)
      source = ChatMediaSources.for_kind(kind)
      next unless source

      unless source.chat_media_exists?(chat_session: chat_session, id: id)
        errors.add(:media_ids, "contains #{kind}:#{id} that does not belong to this chat session")
      end
    end
  end

  def repository_belongs_to_chat_user
    return unless repository && chat_session
    return if Repository.accessible_to(chat_session.user).where(id: repository.id).exists?

    errors.add(:repository, "must be accessible to the chat user")
  end

  def target_epic_matches_repository
    return unless target_epic

    if chat_session && !Epic.accessible_to(chat_session.user).where(id: target_epic.id).exists?
      errors.add(:target_epic, "must be accessible to the chat user")
    end

    repo = effective_repository
    return unless repo && target_epic.repository_id != repo.id

    errors.add(:target_epic, "must belong to the proposal repository")
  end

  def investigation_excludes_epic
    return unless investigation?
    return unless target_epic_id.present? || parent_proposal&.epic?

    errors.add(:base, Job::INVESTIGATION_EPIC_ERROR)
  end
end
