class Job
  # Metadata registry for every semantic reason a Job may be closed. Plugins
  # contribute bookkeeping reasons through the same workflow-kinds provider
  # that owns their Job and Workflow kinds, keeping plugin vocabulary removable.
  module ClosureReason
    CATEGORIES = %w[delivered replaced declined gave_up external bookkeeping cancelled].freeze
    # Categories that mean Syrus walked away from the Job's work: its open PR
    # is closed and its Syrus branch deleted (AbandonedJobCleanup). Delivered
    # work is cleaned up by the landing paths; external closes already closed
    # the PR; bookkeeping Jobs carry no review PR.
    ABANDONING_CATEGORIES = %w[replaced declined gave_up cancelled].freeze

    Entry = Data.define(:reason, :category, :success, :requires_reference, :requires_note,
                        :agent_without_confirmation, :tracks_external_pr_terminal_state) do
      def initialize(reason:, category:, success: false, requires_reference: false, requires_note: false,
                     agent_without_confirmation: false, tracks_external_pr_terminal_state: false)
        raise ArgumentError, "unknown closure category: #{category}" unless CATEGORIES.include?(category.to_s)
        super(reason: reason.to_s, category: category.to_s, success:, requires_reference:, requires_note:,
              agent_without_confirmation:, tracks_external_pr_terminal_state:)
      end
    end

    def self.entry(reason, category, **options) = Entry.new(reason:, category:, **options)

    BUILT_IN_ENTRIES = [
      entry("pr_merged", "delivered", success: true),
      entry("external_pr_merged", "delivered", success: true),
      entry("emergency_landed", "delivered", success: true),
      entry("hotfix_sync_landed", "delivered", success: true),
      entry("investigation_reported", "delivered", success: true),
      entry("already_implemented", "delivered", success: true),
      entry("implemented_elsewhere", "delivered", success: true, requires_reference: true),
      entry("not_needed", "delivered", success: true),
      entry("superseded", "replaced", requires_reference: true),
      entry("duplicate", "replaced", requires_reference: true),
      entry("merged_into", "replaced", requires_reference: true),
      entry("split", "replaced", requires_reference: true),
      entry("obsolete", "declined"),
      entry("wont_do", "declined", requires_note: true),
      entry("out_of_scope", "declined"),
      entry("infeasible", "declined", requires_note: true),
      entry("too_many_failures", "gave_up"),
      entry("too_many_workflows", "gave_up"),
      entry("repair_exhausted", "gave_up"),
      entry("issue_closed", "external"),
      entry("pr_closed", "external"),
      entry("external_pr_closed", "external"),
      # Someone applied the syrus-stop label to the Job's pull request.
      entry("syrus_stop", "external"),
      entry("epic_archived", "external"),
      entry("repository_archived", "external"),
      entry("main_grader", "bookkeeping"),
      entry("preflight_passed", "bookkeeping"),
      entry("preflight_inconclusive", "bookkeeping"),
      entry("deploy", "bookkeeping"),
      entry("local_mode_cancelled", "bookkeeping"),
      entry("cancelled", "cancelled")
    ].freeze

    REGISTRY = Syrus::KindRegistry.new(
      built_in: BUILT_IN_ENTRIES, entry_class: Entry, provider_method: :closure_reasons, key: :reason
    )

    module_function

    LEGACY_ALIASES = {
      "no_changes" => "not_needed",
      "replaced" => "superseded",
      "promotion_landed" => "pr_merged",
      "preempted" => "external_pr_closed",
      "operator_cancelled" => "cancelled"
    }.freeze

    def entries = REGISTRY.entries
    def by_reason = REGISTRY.by_key
    def values = by_reason.keys.freeze
    def fetch(reason) = by_reason.fetch(reason.to_s)
    def find(reason) = by_reason[reason.to_s]
    def successful_values = entries.select(&:success).map(&:reason).freeze
    def external_pr_tracker_values = entries.select(&:tracks_external_pr_terminal_state).map(&:reason).freeze
    def grouped = entries.group_by(&:category)
    def abandoning_values = entries.select { |entry| ABANDONING_CATEGORIES.include?(entry.category) }.map(&:reason).freeze
    def abandoning?(reason) = ABANDONING_CATEGORIES.include?(find(normalize(reason))&.category)
    def normalize(reason) = LEGACY_ALIASES.fetch(reason.to_s, reason.to_s)
  end
end
