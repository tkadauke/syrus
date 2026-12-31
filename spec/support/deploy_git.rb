# frozen_string_literal: true

# Answer Git reads for a checkout with a known revision and release tag.
# Image tests can then use the same Repo as the deploy executable.
module DeploySpec
  class GitCheckout
    def initialize(commit)
      @commit = commit
    end

    def read(argv, **)
      output = case argv
      in [ "git", "rev-parse", /\A--short/, * ]
        @commit[0, argv[2].split("=").last.to_i.nonzero? || 7]
      in [ "git", "rev-parse", * ] then @commit
      in [ "git", "describe", * ] then argv.include?("--long") ? "v1.2.3-4-g#{@commit[0, 7]}" : "v1.2.3"
      else ""
      end
      Deploy::Shell::Result.new(argv:, stdout: output, stderr: "", status: 0)
    end
  end
end
