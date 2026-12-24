# A repository-level condition that makes every Job's retry futile until
# someone changes the repository: its base branch no longer exists on the
# remote, or its .syrus.yml does not parse. It is shown on the repository page
# and holds the repository's main-grader schedule (the poll and the grader
# workflow) until the issue's typed probe passes again; nothing reads a message
# to decide that.
#
# An issue is opened where the failure is classified (a Workflow failing with
# the declared `base_branch_missing` Problem, or the configuration loader
# finding the file invalid) and cleared only by its probe passing.
class RepositoryConfigIssue < ApplicationRecord
  belongs_to :repository

  STATES = %w[open cleared].freeze
  # How long an open issue's probe answer is reused before it is asked again.
  PROBE_INTERVAL = 5.minutes

  validates :kind, inclusion: { in: ->(_) { Kind::BY_NAME.keys } }
  validates :state, inclusion: { in: STATES }

  scope :open_issues, -> { where(state: "open") }

  # What each kind of issue is about and which probe settles it.
  module Kind
    class Base
      class << self
        def kind_name(value = nil)
          return @kind_name = value.to_s if value

          @kind_name
        end
      end

      def name = self.class.kind_name
      def probe = Probes.fetch(self.class.probe_name)
      def probe_context(_repository) = {}
    end

    class BaseBranchMissing < Base
      kind_name "base_branch_missing"
      def self.probe_name = :base_branch_exists
    end

    class InvalidConfiguration < Base
      kind_name "invalid_configuration"
      def self.probe_name = :repository_config
    end

    ALL = [ BaseBranchMissing, InvalidConfiguration ].freeze
    BY_NAME = ALL.index_by(&:kind_name).freeze

    def self.fetch(name) = BY_NAME.fetch(name.to_s).new
  end

  class << self
    # Opens the issue of `kind`, or refreshes the one already open. A cleared
    # issue that comes back is reopened, so one repository has one row per kind.
    def open!(repository, kind:, evidence: {}, now: Time.current)
      issue = find_or_initialize_by(repository_id: repository.id, kind: kind.to_s)
      reopening = issue.new_record? || issue.state != "open"
      issue.assign_attributes(state: "open", evidence: evidence.to_h, cleared_at: nil)
      issue.assign_attributes(detected_at: now, last_probed_at: nil, last_probe_code: nil) if reopening
      issue.save!
      issue
    rescue ActiveRecord::RecordNotUnique
      retry
    end

    # A Workflow failed with the declared Problem: a missing branch is a
    # repository issue only when it is the repository's own base branch.
    def open_from_problem!(repository, problem)
      return unless repository && problem&.code.to_s == "base_branch_missing"

      branch = problem.evidence.to_h[:branch].to_s
      return unless branch.present? && branch == repository.base_default_branch

      open!(repository, kind: Kind::BaseBranchMissing.kind_name, evidence: { branch: branch })
    end

    # The configuration loader's answer for the repository's .syrus.yml: an
    # invalid file opens the issue, a parsed or absent one closes it. An
    # unreadable one says nothing either way.
    def observe_config!(repository, result)
      if result.outcome == :invalid
        open!(repository, kind: Kind::InvalidConfiguration.kind_name, evidence: { note: result.note.to_s.truncate(500) })
      elsif result.determined?
        clear!(repository, kind: Kind::InvalidConfiguration.kind_name)
      end
    end

    def clear!(repository, kind:, now: Time.current)
      open_issues.where(repository_id: repository.id, kind: kind.to_s).find_each do |issue|
        issue.update!(state: "cleared", cleared_at: now)
      end
    end

    # The main-grader schedule is held while any issue stays open after its
    # probe is asked (at most every PROBE_INTERVAL).
    def hold_schedule?(repository, now: Time.current)
      return false unless repository

      recheck!(repository, now: now)
      open_issues.exists?(repository_id: repository.id)
    end

    # Asks each open issue's probe again and clears the ones that pass. A probe
    # that fails or cannot find out leaves the issue open.
    def recheck!(repository, now: Time.current, force: false)
      open_issues.where(repository_id: repository.id).find_each do |issue|
        next unless force || issue.probe_due?(now)

        issue.recheck!(now: now)
      end
    end
  end

  def probe_due?(now = Time.current)
    last_probed_at.nil? || last_probed_at <= now - PROBE_INTERVAL
  end

  def recheck!(now: Time.current)
    kind_policy = Kind.fetch(kind)
    result = kind_policy.probe.call(repository: repository, **kind_policy.probe_context(repository), **probe_evidence)
    attrs = { last_probed_at: now, last_probe_code: result.code&.to_s }
    attrs.merge!(state: "cleared", cleared_at: now) if result.passed?
    update!(attrs)
    result
  end

  def as_json_for_page
    {
      id: id,
      kind: kind,
      state: state,
      evidence: evidence.to_h,
      detected_at: detected_at&.iso8601,
      last_probed_at: last_probed_at&.iso8601,
      last_probe_code: last_probe_code
    }
  end

  private

  # The branch an issue was opened for, when it names one.
  def probe_evidence
    branch = evidence.to_h["branch"].presence
    branch ? { branch: branch } : {}
  end
end
