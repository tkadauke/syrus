# frozen_string_literal: true

module Deploy
  # The git side of a deploy: what revision is being shipped, whether the tree
  # is fit to ship, and the release tags that record what landed.
  class Repo
    # The tag length GitHub-built images use. `git rev-parse --short` picks a
    # length from the object count, which differs between this machine (every
    # branch, stash and worktree) and a CI checkout, so the two would name the
    # same commit differently. A fixed minimum length makes both sides compute
    # the same tag for a commit; --short=N only grows past N to stay unambiguous.
    GITHUB_TAG_LENGTH = 10

    attr_reader :shell, :reporter, :revision

    # +revision+ names the commit --from-github deploys, and switches the tag
    # to the fixed GitHub length. Nil keeps the local-build behaviour: the tag
    # is HEAD's default short SHA.
    def initialize(shell:, reporter:, revision: nil)
      @shell = shell
      @reporter = reporter
      @revision = revision
    end

    # Porcelain status, not `diff-index`. `diff-index` trusts cached stat
    # information and reports a false positive after a file is touched and
    # restored byte-for-byte -- which makes an interactive `git status` look
    # like it "fixed" the deploy, because running it is what refreshed the
    # index. Porcelain status performs that refresh itself, and also catches
    # untracked files, which a deploy from a dirty tree has no business
    # ignoring.
    def assert_clean!
      dirty = git("status", "--porcelain=v1", "--untracked-files=normal").out
      return if dirty.strip.empty?

      raise Failure.new("uncommitted changes — commit or stash first", detail: dirty)
    end

    def sha
      @sha ||= if revision
        git("rev-parse", "--short=#{GITHUB_TAG_LENGTH}", commit).out.strip
      else
        git("rev-parse", "--short", "HEAD").out.strip
      end
    end

    # The full commit SHA being deployed. GitHub names runs and commits by it.
    def commit
      @commit ||= begin
        result = git("rev-parse", "--verify", "--quiet", "#{revision || "HEAD"}^{commit}")
        unless result.success?
          raise Failure.new("#{revision} is not a commit in this checkout",
            detail: "git fetch origin, or name the commit by its SHA")
        end
        result.out.strip
      end
    end

    # Whether the commit being deployed is the one checked out here. Anything
    # that runs this checkout's code -- the eager-load probe -- only says
    # something about the deploy when it is.
    def deploying_head?
      commit == git("rev-parse", "HEAD").out.strip
    end

    def branch
      @branch ||= git("rev-parse", "--abbrev-ref", "HEAD").out.strip
    end

    def release_version
      @release_version ||= nonempty(git("describe", "--tags", "--abbrev=0", "--match", "v[0-9]*").out.strip.delete_prefix("v"))
    end

    def version_description
      @version_description ||= nonempty(git("describe", "--tags", "--long", "--match", "v[0-9]*").out.strip.delete_prefix("v"))
    end

    # The commit's committer time in UTC as YYYYMMDDHHMMSS. Commits land on
    # main through the merge train, which stamps the landing time, so these
    # sort in landing order -- what a cluster's image policy needs to pick the
    # newest build (CiImages#cluster_tag).
    def committed_at_stamp
      @committed_at_stamp ||= begin
        epoch = git("log", "-1", "--format=%ct", commit).out.strip
        raise Failure.new("#{commit} has no committer time") unless epoch.match?(/\A\d+\z/)

        Time.at(epoch.to_i).utc.strftime("%Y%m%d%H%M%S")
      end
    end

    # The revision whose images this build can be compared against, so an
    # unchanged plugin image is re-tagged in the registry instead of rebuilt.
    # Prefer the cluster that is actually being deployed to; deploying only
    # staging and diffing against production's tag would compare against a
    # revision this build is not replacing.
    def image_base_sha(prefer_production:, prefer_staging:)
      candidates = []
      candidates << "production" if prefer_production
      candidates << "staging" if prefer_staging

      candidates.each do |ref|
        next unless tag_exists?(ref)

        return git("rev-parse", "--short", "#{ref}^{commit}").out.strip
      end
      nil
    end

    def paths_unchanged_since?(base_sha, path)
      git("diff", "--quiet", "#{base_sha}..#{sha}", "--", path).success?
    end

    def tag_exists?(ref)
      git("rev-parse", "--verify", "--quiet", "#{ref}^{commit}").success?
    end

    # The release tag is a record, not a trigger; nothing watches it. It is
    # force-moved because it names "what is deployed", which is a position, not
    # a history.
    def move_release_tag(name)
      shell.write([ "git", "tag", "-f", name, sha ])
      remote = git("ls-remote", "--tags", "origin", "refs/tags/#{name}").out
      expected = remote.lines.filter_map do |line|
        remote_sha, ref = line.split
        remote_sha if ref == "refs/tags/#{name}"
      end.first.to_s
      shell.write([ "git", "push", "--force-with-lease=refs/tags/#{name}:#{expected}", "origin", name ])
    end

    def toplevel
      @toplevel ||= git("rev-parse", "--show-toplevel").out.strip
    end

    private

    def git(*args)
      shell.read([ "git", *args ], label: "git")
    end

    # bin/deploy loads no Rails, so no ActiveSupport `presence`.
    def nonempty(value)
      value.empty? ? nil : value
    end
  end
end
