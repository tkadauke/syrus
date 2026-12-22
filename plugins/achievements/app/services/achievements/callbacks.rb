module Achievements
  module Callbacks
    include Syrus::Plugin::Callbacks

    # A bad definition set must not stop the instance from booting; it is
    # reported loudly instead. Evaluation work refuses unknown keys on its own.
    def self.on_boot
      problems = Achievements::Registry.default.problems
      Rails.logger.error("[achievements] invalid definition registry: #{problems.join('; ')}") unless problems.empty?
      enqueue_reconciliation
    end

    # First activation of this catalog version, including installations that
    # already had the plugin enabled before the version shipped.
    def self.on_enable = enqueue_reconciliation

    def self.enqueue_reconciliation
      Achievements::ReconciliationJob.enqueue_if_needed
    rescue StandardError => error
      # Boot and enablement must never fail on a missing table or queue; the
      # next boot or enable tries again.
      Rails.logger.warn("[achievements] could not schedule reconciliation: #{error.class}: #{error.message}")
    end
  end
end
