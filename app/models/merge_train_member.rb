class MergeTrainMember < ApplicationRecord
  STATES = %w[ included merged failed ejected ].freeze

  belongs_to :merge_train
  belongs_to :job

  delegate :repository, :repository_id, to: :merge_train

  validates :state, inclusion: { in: STATES }
  validates :position, presence: true
  validates :job_id, uniqueness: { scope: :merge_train_id }
  validates :position, uniqueness: { scope: :merge_train_id }
end
