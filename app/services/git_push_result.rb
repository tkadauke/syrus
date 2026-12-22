# Classifies a failed `git push --porcelain` from its structured outcome: the
# command that failed and the per-ref status lines git documents for porcelain
# output (`<flag> TAB <from>:<to> TAB <summary> (<reason>)`). Progress output,
# hook messages and remote banners are never inspected, so a number or phrase in
# them cannot change the outcome.
#
# Outcomes:
#   :non_fast_forward - the remote tip moved; fetching and rebasing can recover
#   :rejected         - the remote declined the update (protection, hook,
#                       existing ref); retrying the same push cannot help
#   :transport        - a ref failed server-side, or no ref was evaluated and
#                       the core transport classifier (GitTransportErrors)
#                       recognises a network/server failure; callers may retry
#   :failed           - no ref was evaluated and the failure is not transport
#                       (authentication, permissions, missing repository)
#   :not_a_push       - the failed command was not a push
class GitPushResult
  RefStatus = Data.define(:flag, :ref, :summary, :reason) do
    def rejected? = flag == "!"
  end

  # Reasons git reports for a local "[rejected]" status when the remote tip is
  # not an ancestor of what is being pushed.
  NON_FAST_FORWARD_REASONS = [ "non-fast-forward", "fetch first" ].freeze
  STATUS_LINE = /\A(?<flag>[ +\-*=!])\t(?<ref>[^\t]*)\t(?<summary>[^\t]*)\z/
  SUMMARY = /\A(?<status>\[[^\]]+\])?[^(]*(?:\((?<reason>[^)]*)\))?\s*\z/

  Outcome = Data.define(:kind, :refs) do
    def non_fast_forward? = kind == :non_fast_forward
    def transient? = kind == :transport
    def permanent? = !transient?
  end

  def self.parse(output)
    output.to_s.each_line.filter_map do |line|
      match = STATUS_LINE.match(line.chomp)
      next unless match

      detail = SUMMARY.match(match[:summary])
      RefStatus.new(flag: match[:flag], ref: match[:ref],
        summary: detail && detail[:status].to_s, reason: detail && detail[:reason].to_s)
    end
  end

  def self.classify(error)
    argv = error.respond_to?(:command) ? Array(error.command) : []
    return Outcome.new(kind: :not_a_push, refs: []) unless argv.include?("push")

    refs = parse(error.output)
    rejected = refs.select(&:rejected?)
    kind =
      if refs.empty? then GitTransportErrors.transient?(error.output) ? :transport : :failed
      elsif rejected.any? { |ref| ref.summary == "[remote failure]" } then :transport
      elsif rejected.any? && rejected.all? { |ref| ref.summary == "[rejected]" && NON_FAST_FORWARD_REASONS.include?(ref.reason) }
        :non_fast_forward
      else :rejected
      end
    Outcome.new(kind:, refs:)
  end

  def self.non_fast_forward?(error) = classify(error).non_fast_forward?
end
