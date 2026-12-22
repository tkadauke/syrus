module Achievements
  # One user's deliberate request to see a historical unlock's reveal again.
  # Historical unlocks are silent for everyone by default, so this explicit,
  # per-user row is the only way one becomes a pending reveal. It is never
  # created by viewing a profile or the Annals.
  class Replay < ApplicationRecord
    self.table_name = "achievements_replays"

    belongs_to :unlock, class_name: "Achievements::Unlock", inverse_of: :replays

    validates :user_id, presence: true
    validates :user_id, uniqueness: { scope: :unlock_id }
  end
end
