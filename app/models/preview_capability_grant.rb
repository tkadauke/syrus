# One decision a user made, in trusted Syrus chrome, to let an interactive
# preview use a capability. Rows are authority and nothing else: the preview
# page never sees them and cannot create one.
#
#   once    -- bound to one viewer; consumed by exactly one brokered use and
#              discarded after a short window if unused
#   session -- bound to one viewer (one mounted preview frame) and the signed
#              token's expiry
#   always  -- bound to the user and the repository (or, for a chat without
#              one, the chat) and the exact capability scope, until revoked
#
# "Deny" is not a row: a refusal grants nothing and is remembered only by the
# chrome for the life of the frame.
class PreviewCapabilityGrant < ApplicationRecord
  ONCE_TTL = 2.minutes

  belongs_to :user
  belongs_to :chat_session
  belongs_to :repository, optional: true

  validates :capability, inclusion: { in: PreviewSession::Capability::KINDS }
  validates :duration, inclusion: { in: PreviewSession::Capability::DURATIONS }
  validates :scope_key, :preview_panel_id, presence: true
  validates :viewer_id, presence: true, unless: -> { duration == "always" }

  scope :live, -> { where(revoked_at: nil, consumed_at: nil).where("expires_at IS NULL OR expires_at > ?", Time.current) }

  def capability_object = PreviewSession::Capability.from_scope(capability, scope_key)

  def revoke!(at: Time.current) = update!(revoked_at: at)

  # Atomically claims a once-grant: of two concurrent uses (or a replay) one
  # wins and the other sees false.
  def consume!
    now = Time.current
    self.class.where(id: id, consumed_at: nil, revoked_at: nil)
      .where("expires_at IS NULL OR expires_at > ?", now)
      .update_all(consumed_at: now).positive?
  end
end
