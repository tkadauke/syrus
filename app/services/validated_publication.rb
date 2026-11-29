# What a new publication branch means relative to the Workflow's validated
# implementation head -- the head every review and grader judged.
#
# Publishing is supposed to carry that head (or its stack-base replay onto
# the live parent). A branch with nothing against its base is only a genuine
# "no changes" outcome when the validated changes themselves are already in
# the base. The same empty branch can also mean the workspace lost them: a
# replay that started from the wrong commit, or a checkout rebuilt without the
# implementation. Both look identical from `git diff base...HEAD`, so they are
# told apart by the validated head's own changes:
#
#   :publishes        HEAD has changes against the base; nothing to decide
#   :carried          HEAD is or contains the validated head, so the
#                     validated head itself has nothing against the base
#   :already_in_base  every path the validated head changed (against the base
#                     it was built on) already reads the same in the base --
#                     what `git rebase` reports as "patch contents already
#                     upstream"; a real no-change outcome
#   :lost             the validated changes are not in the base and not in
#                     HEAD: the publication dropped them, so it must start
#                     over from the validated head
#   :unavailable      the validated head is not in this checkout, so nothing
#                     can be proven
#
# `git` is anything with GitRunner's `run` (the simulator passes its
# SimulatedGit), so the simulator decides with this same code.
class ValidatedPublication
  Verdict = Data.define(:status, :validated_head, :own_base, :base_ref, :paths) do
    def to_h
      {
        "status" => status.to_s, "validated_head" => validated_head, "own_base" => own_base,
        "base_ref" => base_ref, "validated_paths" => paths
      }.compact
    end
  end

  def self.classify(...) = new(...).classify

  # own_base: the commit the validated head's own work starts from (for a
  # stacked Job, the parent head it was built on). Defaults to the merge base
  # with base_ref, which for an unstacked Job is exactly that.
  def initialize(git:, path:, validated_head:, base_ref:, own_base: nil)
    @git = git
    @path = path.to_s
    @validated = validated_head.to_s
    @base_ref = base_ref.to_s
    @own_base = own_base.presence
  end

  def classify
    return verdict(:publishes) if changes_against_base?
    return verdict(:unavailable) unless commit_available?(@validated)
    return verdict(:carried) if head == @validated || ancestor?(@validated, "HEAD")

    own = @own_base || merge_base(@validated, @base_ref)
    return verdict(:lost, own_base: own) if own.blank? || !ancestor?(own, @validated)

    paths = changed_paths(own, @validated)
    return verdict(:already_in_base, own_base: own, paths: paths) if paths.empty?

    differing = changed_paths(@base_ref, @validated) & paths
    verdict(differing.empty? ? :already_in_base : :lost, own_base: own, paths: paths)
  end

  private

  def verdict(status, own_base: @own_base, paths: nil)
    Verdict.new(status: status, validated_head: @validated, own_base: own_base, base_ref: @base_ref, paths: paths)
  end

  def changes_against_base?
    @git.run("diff", "--name-only", "#{@base_ref}...HEAD", chdir: @path).strip.present?
  end

  def changed_paths(from, to)
    @git.run("diff", "--name-only", "--no-renames", from, to, chdir: @path).lines.map(&:strip).reject(&:blank?)
  end

  def head
    @git.run("rev-parse", "HEAD", chdir: @path).strip
  end

  def merge_base(a, b)
    @git.run("merge-base", a, b, chdir: @path).strip.presence
  rescue GitRunner::GitError
    nil
  end

  def ancestor?(ancestor, descendant)
    @git.run("merge-base", "--is-ancestor", ancestor, descendant, chdir: @path)
    true
  rescue GitRunner::GitError
    false
  end

  def commit_available?(sha)
    @git.run("cat-file", "-e", "#{sha}^{commit}", chdir: @path)
    true
  rescue GitRunner::GitError
    false
  end
end
