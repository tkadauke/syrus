# A user's own default for previewing checked-in HTML from a repository: render
# it inert (static), let it run script behind the capability broker
# (interactive), or ask every time (ask).
#
# The row is keyed by (user, repository) and is only ever written through the
# signed-in user's own request. `.syrus.yml` and repository content have no way
# to set or influence it, so a repository cannot grant itself trust.
class RepositoryPreviewPreference < ApplicationRecord
  MODES = %w[ static interactive ask ].freeze
  DEFAULT_MODE = "ask".freeze

  belongs_to :user
  belongs_to :repository

  validates :mode, inclusion: { in: MODES }
  validates :repository_id, uniqueness: { scope: :user_id }

  # The mode this user gets for a repository they have never configured.
  def self.mode_for(user, repository)
    return DEFAULT_MODE unless user && repository

    find_by(user_id: user.id, repository_id: repository.id)&.mode || DEFAULT_MODE
  end

  # A concrete execution mode (static/interactive) for one preview, or nil when
  # the user must be asked. An explicit per-preview override wins over the
  # stored default; anything that is not a concrete mode is ignored.
  def self.effective_mode(user, repository, override: nil)
    concrete = PreviewSession::Policy::MODES
    return override.to_s if concrete.include?(override.to_s)

    stored = mode_for(user, repository)
    concrete.include?(stored) ? stored : nil
  end
end
