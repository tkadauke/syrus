# frozen_string_literal: true

# Answer Git reads for a checkout with a known revision and release tag.
# Image tests can then use the same Repo as the deploy executable.
module DeploySpec
  class GitCheckout
    # 2026-12-31 18:04:38 UTC.
    COMMITTED_AT = 1_798_740_278

    def initialize(commit)
      @commit = commit
    end

    def read(argv, **)
      output = case argv
      in [ "git", "rev-parse", /\A--short/, * ]
        @commit[0, argv[2].split("=").last.to_i.nonzero? || 7]
      in [ "git", "rev-parse", * ] then @commit
      in [ "git", "describe", * ] then argv.include?("--long") ? "v1.2.3-4-g#{@commit[0, 7]}" : "v1.2.3"
      in [ "git", "log", "-1", "--format=%ct", * ] then COMMITTED_AT.to_s
      else ""
      end
      Deploy::Shell::Result.new(argv:, stdout: output, stderr: "", status: 0)
    end
  end
end
