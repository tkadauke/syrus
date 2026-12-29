class MergeTrainMember < ApplicationRecord
  STATES = %w[ included merged failed ejected ].freeze

  belongs_to :merge_train
  belongs_to :job

  # An anchor's most recent Run may describe a previous integration branch.
  # Only use member commits as the fallback before the first PR poll.
  def self.head_for(job)
    job.mergeability_head_sha.presence || job.pr_checks_sha.presence ||
      job.runs.where.not(trigger_kind: "merge_train").where.not(head_sha: [ nil, "" ])
        .reorder(created_at: :desc, id: :desc).pick(:head_sha)
  end

  delegate :repository, :repository_id, to: :merge_train

  validates :state, inclusion: { in: STATES }
  validates :position, presence: true
  validates :job_id, uniqueness: { scope: :merge_train_id }
  validates :position, uniqueness: { scope: :merge_train_id }
end
