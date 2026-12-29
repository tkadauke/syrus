# One failure, in the shared vocabulary (workflow-engine-v3 primitive A).
#
# A code from Problem::Kind plus the structured evidence that identified it.
# The code is what every control plane agrees on; the evidence is what a human
# or an adjudicator needs to decide whether the code was right.
#
#   Problem[:branch_diverged, evidence: { expected_sha:, observed_sha: })
#
# A1 introduces the vocabulary and the value; it does not change how any plane
# currently remediates. The existing classifiers keep writing the strings they
# always wrote -- those strings are now declared as aliases of a code here, so
# the translations are checkable.
#
# Provenance records how the code was identified, so a reader can tell a fact
# from a guess without re-reading any text:
#
#   structured    -- an exit status, exception class, vendor error field or a
#                    code the raising step declared itself
#   text_fallback -- a registered source adapter (FailureProblems) had only
#                    text to read and matched it as a last resort
#   inferred      -- a consumer worked the code out after the fact
#
# Provenance describes the evidence, not the failure, so it does not take part
# in equality: the same failure is the same Problem however it was found.
class Problem
  PROVENANCES = %w[structured text_fallback inferred].freeze

  attr_reader :evidence, :provenance, :missing_base_branch, :required_revision

  REQUIRED_REVISIONS = { "required_commit_unavailable" => :expected_sha, "handoff_fix_missing" => :fix_head_sha }.freeze

  def self.[](code, evidence: {}, provenance: :structured)
    new(code, evidence: evidence, provenance: provenance)
  end

  def self.provenance_name(value)
    name = value.to_s
    PROVENANCES.include?(name) ? name : nil
  end

  # Builds from whatever name a plane happens to use -- a run classification,
  # a Step `failure_code`, or a reconciler issue kind. Returns nil for a name
  # no plane has declared, so callers can fall back instead of raising.
  def self.resolve(name, evidence: {}, provenance: :structured)
    entry = Kind.resolve(name)
    return nil unless entry

    new(entry.code, evidence: evidence, provenance: provenance)
  end

  # The Problem a failed Run carries: its diagnostic's declared code, else the
  # code its own `agent_outcome` names (a structured field the failing side
  # wrote, looked up exactly). With neither, or no Run at all, the failure is
  # an `application_error` marked `inferred`, because nothing classified it.
  def self.from_run(run, evidence: {})
    diagnostic = run&.run_diagnostic
    evidence = evidence.merge(run_id: run.id) if run
    declared = resolve(diagnostic.problem_code, evidence: evidence, provenance: diagnostic.problem_provenance || :inferred) if diagnostic&.problem_code.present?
    declared ||= resolve(run.agent_outcome, evidence: evidence) if run&.agent_outcome.present?
    declared || new("application_error", evidence: evidence, provenance: :inferred)
  end

  def initialize(code, evidence: {}, provenance: :structured)
    @entry = Kind.fetch(code)
    @evidence = evidence.to_h.freeze
    # Bind recovery to the resource identified by the source. Only the
    # typed fields of that Problem may name the branch or revision.
    fields = @evidence.symbolize_keys
    @missing_base_branch = fields[:branch] if @entry.code == "base_branch_missing"
    @required_revision = fields[REQUIRED_REVISIONS.fetch(@entry.code)] if REQUIRED_REVISIONS.key?(@entry.code)
    @provenance = self.class.provenance_name(provenance) or
      raise ArgumentError, "unknown provenance #{provenance.inspect}; expected one of #{PROVENANCES.join(", ")}"
    freeze
  end

  PROVENANCES.each do |name|
    define_method(:"#{name}?") { provenance == name }
  end

  def code = @entry.code
  def scope = @entry.scope
  def retryable? = @entry.retryable
  def default_remediation = @entry.default_remediation
  def label = @entry.label

  def to_s = code
  def ==(other) = other.is_a?(Problem) && other.code == code && other.evidence == evidence
  alias eql? ==
  def hash = [ code, evidence ].hash

  def inspect = "#<Problem #{code}#{evidence.any? ? " #{evidence.inspect}" : ""} #{provenance}>"
end
