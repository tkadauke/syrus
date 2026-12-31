module Terminal
  class Session < Syrus::Host::Record
    self.table_name = "terminal_sessions"

    include Syrus::Host::TracksFinishedAt

    OUTCOMES = %w[ exited killed orphaned ].freeze

    belongs_to :user
    belongs_to :workflow, optional: true
    belongs_to :chat_session, optional: true

    scope :running_for, ->(user) { running.where(user: user) }

    before_validation :default_auth_token, on: :create

    validates :name, :working_directory, :auth_token, :started_at, presence: true
    validates :outcome, inclusion: { in: OUTCOMES, allow_nil: true }

    def relay_ready? = relay_address.present?

    def target_queue_name = queue_name.presence || "chat"

    private

    def default_auth_token
      self.auth_token ||= SecureRandom.hex(32)
    end
  end
end
