require "set"

class EpicDependency < ApplicationRecord
  belongs_to :epic
  belongs_to :depends_on_epic, class_name: "Epic", optional: true
  belongs_to :depends_on_job, class_name: "Job", optional: true
  belongs_to :unresolved_chat_proposal, class_name: "ChatProposal", optional: true

  validates :depends_on_epic_id, uniqueness: { scope: [ :epic_id, :derived ] }, if: :depends_on_epic_id?
  validates :satisfaction_mode, inclusion: { in: JobDependency::SATISFACTION_MODES }
  validate :validate_requirement
  validate :exactly_one_target
  validate :no_self_reference
  validate :no_cycle

  after_commit :reconcile_derived_edge, on: %i[create update destroy], unless: :derived?
  after_commit :refresh_dependent_epic

  scope :pending, -> { where(depends_on_epic_id: nil, depends_on_job_id: nil) }

  def self.effective(records)
    records.group_by do |dependency|
      if dependency.depends_on_epic_id.present?
        [ :epic, dependency.epic_id, dependency.depends_on_epic_id ]
      else
        [ :row, dependency.id ]
      end
    end.values.map { |duplicates| duplicates.find { |dependency| !dependency.derived? } || duplicates.first }
  end

  # Pending Job and Epic cards both hold admission until confirmation.
  def pending?
    depends_on_epic_id.nil? && depends_on_job_id.nil?
  end

  def resolved?
    !pending?
  end

  def dependency_succeeded?
    return false if pending?
    return JobDependency::SatisfactionModes.for(self).dependency_succeeded? if depends_on_job_id.present?

    depends_on_epic.done?
  end

  def resolve!(depends_on_epic: nil, depends_on_job: nil)
    raise "already resolved" if resolved?
    unless (depends_on_job && unresolved_chat_proposal.direct_job_proposal?) ||
           (depends_on_epic && unresolved_chat_proposal.epic?)
      raise ArgumentError, "dependency target does not match the proposal kind"
    end

    update!(depends_on_epic: depends_on_epic, depends_on_job: depends_on_job, unresolved_chat_proposal: nil)
  end

  private

  def validate_requirement
    return unless JobDependency::SATISFACTION_MODES.include?(satisfaction_mode)

    if depends_on_epic_id || unresolved_chat_proposal&.epic?
      errors.add(:satisfaction_mode, :invalid) unless satisfaction_mode == "success"
    elsif epic_id && depends_on_job&.epic_id == epic_id && !depends_on_job.closed?
      errors.add(:depends_on_job, :invalid)
    end
    JobDependency::SatisfactionModes.for(self).validate!
  end

  def exactly_one_target
    target_count = [
      depends_on_epic_id.present?,
      depends_on_job_id.present?,
      unresolved_chat_proposal_id.present?
    ].count(true)

    errors.add(:base, "must reference exactly one dependency target") unless target_count == 1
  end

  def no_self_reference
    return if depends_on_job_id.present?
    return if epic_id.blank? || depends_on_epic_id.blank?

    errors.add(:depends_on_epic, "can't be the same Epic") if epic_id == depends_on_epic_id
  end

  def no_cycle
    return if depends_on_job_id.present?
    return if epic_id.blank? || depends_on_epic_id.blank?
    return if epic_id == depends_on_epic_id

    errors.add(:depends_on_epic, "would create a cycle") if reaches_epic?(depends_on_epic_id, epic_id, Set.new)
  end

  def reaches_epic?(current_id, target_id, seen)
    return true if current_id == target_id
    return false if seen.include?(current_id)

    seen << current_id
    self.class.where(epic_id: current_id).pluck(:depends_on_epic_id).compact.any? do |next_id|
      reaches_epic?(next_id, target_id, seen)
    end
  end

  def refresh_dependent_epic
    return unless epic&.persisted?

    epic.dependencies.reload
    epic.refresh_auto_state!
    epic.block_queued_jobs_if_dependencies_unsatisfied!
  end

  def reconcile_derived_edge
    EpicDependencies::DerivedEdgeReconciler.reconcile_explicit_edge(self)
  end
end
