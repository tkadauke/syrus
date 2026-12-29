# One row per user, used only as the provider-account reservation's mutex.
#
# The reservation used to lock the user's own row. Taken inside a caller's
# transaction, that lock is held until the outermost transaction commits --
# tens of seconds for a large proposal confirm -- and the user's row is also
# what every live-socket frame locks to fence credential revocation and what
# every app event bumps for its sequence. Those waited out the lock timeout
# behind unrelated work, so the UI stalled and disconnected. Nothing else
# locks this row, and the reservation takes it with NOWAIT, so holding it to
# commit costs only a concurrent reservation its mutex.
class ProviderReservationLock < ApplicationRecord
  belongs_to :user

  def self.row_for(user)
    find_by(user_id: user.id) || create_or_find_by!(user_id: user.id)
  end
end
