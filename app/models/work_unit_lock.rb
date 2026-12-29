class WorkUnitLock < ApplicationRecord
  belongs_to :work_unit

  scope :active, -> { where(released_at: nil) }

  # New launches and resumed units both insert lane rows. Hold the same
  # repository mutex as train admission until the insert commits.
  before_create :serialize_landing

  def self.serialize_landing!(repository_id)
    Repository.lock.where(id: repository_id).pick(:id)
  end

  def self.landing_for(repository_id)
    key = WorkDefinitions.landing_branch_lock_key(repository_id, nil)
    active.where("active_lock_key = ? OR active_lock_key LIKE ?", key, "#{key}:%")
  end

  before_validation :set_acquired_at, on: :create
  before_validation :sync_active_lock_key

  validates :lock_key, presence: true
  validates :active_lock_key, uniqueness: true, allow_blank: true
  validates :acquired_at, presence: true

  def active?
    released_at.nil?
  end

  def release!
    update!(released_at: released_at || Time.current, active_lock_key: nil)
  end

  private

  def serialize_landing
    return unless active? && lock_key.start_with?("landing:repository:")

    self.class.serialize_landing!(lock_key.split(":", 4).fetch(2))
  end

  def set_acquired_at
    self.acquired_at ||= Time.current
  end

  def sync_active_lock_key
    self.active_lock_key = released_at.present? ? nil : lock_key
  end
end
