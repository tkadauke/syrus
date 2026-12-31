class WorkflowVisualEvidence < ApplicationRecord
  include HasConfigurableRetention

  configurable_retention setting_key: :draft_visual_evidence_retention_days, unit: :days

  # The review page shows each piece of evidence as a thumbnail of this size.
  THUMBNAIL = { resize_to_limit: [ 640, 480 ] }.freeze

  belongs_to :workflow
  belongs_to :run
  belongs_to :step
  has_one_attached :image

  validates :stable_id, :sequence, :status, :captured_at, :content_digest, presence: true
  validates :stable_id, uniqueness: true
  validates :sequence, uniqueness: { scope: :run_id }
  validates :status, inclusion: { in: %w[draft submitted] }

  scope :prunable, -> { where(status: "draft") }

  before_validation { self.stable_id ||= SecureRandom.uuid }

  # Made on its first view, a thumbnail cost three object-store round trips on
  # the request path -- read the original, store the thumbnail, read it back --
  # and a review page asks for all of its evidence at once, so they queued
  # behind each other: seconds each, half a minute while storage was slow.
  # It is made once the evidence is recorded instead; a view that comes first
  # still makes it itself.
  after_create_commit { VisualEvidenceThumbnailJob.perform_later(id) }

  def promote!
    update!(status: "submitted", submission_failed_at: nil)
  end

  def submitted? = status == "submitted"

  def mark_submission_failed!
    update_column(:submission_failed_at, Time.current)
  end
end
