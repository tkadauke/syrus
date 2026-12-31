class NavigationUsage < ApplicationRecord
  belongs_to :user

  LIMIT = 100
  RETENTION = 90.days
  HALF_LIFE = 14.days
  COUNTER_LIMIT = 64

  scope :recent, -> { where(updated_at: RETENTION.ago..).order(updated_at: :desc, id: :desc).limit(LIMIT) }

  def self.record(user, target, explicit:, foreground:)
    return unless explicit || foreground

    user.with_lock do
      now = Time.current
      rows = where(user:)
      rows.where(updated_at: ...now - RETENTION).delete_all
      row = rows.find_or_initialize_by(target_id: target.fetch(:id))
      row.assign_attributes(owner: target.fetch(:owner), parent_id: target[:parentId])
      row.visits = [ row.decayed(row.visits, now) + (foreground ? 1 : 0), COUNTER_LIMIT ].min
      row.selections = [ row.decayed(row.selections, now) + (explicit ? 1 : 0), COUNTER_LIMIT ].min
      row.last_visited_at = now if foreground
      row.last_selected_at = now if explicit
      row.update!(updated_at: now)
      overflow = rows.order(updated_at: :desc, id: :desc).offset(LIMIT).pluck(:id)
      rows.where(id: overflow).delete_all if overflow.any?
    end
  end

  def decayed(value, now)
    updated_at ? value * decay(updated_at, now) : 0
  end

  # Normalize to diminishing weights. A single selection matters more than
  # a passive visit, and old favorites never consume this retention budget.
  def weights(now)
    { frequency: weight(decayed(visits, now)), picks: weight(decayed(selections, now)),
      recency: last_visited_at ? decay(last_visited_at, now, 2.days) : 0 }
  end

  private

  def weight(count) = count / (count + 2.0)
  def decay(time, now, period = HALF_LIFE) = 0.5**([ now - time, 0 ].max / period.to_f)
end
