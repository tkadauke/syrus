module Monitors
  # One deploy of a target: the revision it was at, the revision it is at now
  # and when that was seen. Immutable. It is recorded only for a change of
  # revision, whether the scheduler read the change from the target's revision
  # source or a deploy pipeline announced it.
  class DeployEvent < Syrus::Host::Record
    self.table_name = "monitors_deploy_events"

    SOURCES = %w[detected announced].freeze
    REVISION_MAX_LENGTH = 255

    belongs_to :target, class_name: "Monitors::Target", inverse_of: :deploy_events

    validates :source, inclusion: { in: SOURCES }
    validates :new_revision, presence: true, length: { maximum: REVISION_MAX_LENGTH }
    validates :old_revision, length: { maximum: REVISION_MAX_LENGTH }, allow_nil: true
    validates :occurred_at, presence: true

    scope :chronological, -> { order(:occurred_at, :id) }

    def readonly? = persisted?

    def to_entry
      {
        id: id,
        old_revision: old_revision,
        new_revision: new_revision,
        source: source,
        occurred_at: occurred_at.iso8601
      }
    end
  end
end
