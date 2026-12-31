module Steps
  # Config-driven codegen pass. Runs after Format and before the grader
  # retry loop's check phase, on *every* iteration — a fix iteration can
  # touch `sources` again just as easily as the first agentic turn did.
  #
  # `.syrus.yml`'s `generated:` array (`GeneratedStep#command`/`sources`/
  # `generates`/`codegen_ignore`) drives it the same diff-scoped way Format
  # uses `formatters:`: an entry runs only when this iteration's diff
  # touches its `sources` glob (an entry with no `sources` configured
  # always runs). Landing uses default-branch declarations and allows only
  # their generated outputs. A commit is only needed if the output differs from
  # what's committed, so this doubles as the `regen == committed` check the
  # `GeneratedStep` doc comment describes. Entries marked `codegen_ignore`
  # are skipped here: that flag exists precisely because their generator is
  # non-deterministic across environments (e.g. `db:schema:dump`'s SQLite
  # vs. MySQL adapter output), so auto-running and auto-committing their
  # output here would introduce environment-specific noise rather than fix
  # anything — that assertion is grader-validated, not diff-validated.
  #
  # There is no plugin-provided default for codegen — it's inherently
  # repo-specific (protobuf vs. GraphQL vs. Rails schema dump vary too much
  # to guess) — so this step simply no-ops when `generated:` isn't
  # configured. `generated: false` (or `off`) explicitly opts out.
  class Generate < Base
    include GradeLoopMember
    include DiffScopedAutofix

    PENDING_GENERATION = "pending_landing_generation".freeze

    def self.pending_generation(workflow)
      workflow.artifact(PENDING_GENERATION) if workflow.landing_workflow?
    end

    # Grade-loop recovery can jump straight to fanout. An interrupted or
    # rejected generation must be resolved before grading or publication.
    def self.require_verified_landing!(workflow)
      return unless pending_generation(workflow)

      raise StepFailed, "Landing generation is unverified. Retry generation from its original revision."
    end

    def call
      workspace.setup
      return generate unless workflow.landing_workflow?

      # Save the input outside the checkout before any generator can move
      # HEAD. Check it even on retries that would otherwise skip generation.
      git = streaming_git
      head = git.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip
      pending = self.class.pending_generation(workflow)
      if pending && pending.fetch("head") != head
        raise StepFailed, "Checkout differs from the saved landing generation baseline. Restore the original revision before retrying."
      end
      raise StepFailed, "Landing generation requires a clean checkout" if landing_changes(git).any?

      workflow.set_artifact!(PENDING_GENERATION, { "head" => head, "step_id" => step.id })
      generate(landing_head: head)
      workflow.delete_artifacts!(PENDING_GENERATION)
    end

    private

    def generate(landing_head: nil)
      files = changed_files
      if files.empty?
        log("[generate] no changed files this iteration — skipping")
        return
      end

      entries = entries_for(landing_head ? landing_config : load_syrus_yml, files)
      if entries.empty?
        log("[generate] no applicable generators — skipping")
        return
      end

      message = "Generate: apply deterministic code generation"
      if landing_head
        generate_for_landing(entries, message, landing_head)
      else
        run_commands(entries.map(&:command))
        commit_agent_changes(message)
      end
    end

    def landing_config
      result = RepoDefaultBranchSyrusYml.for_job(job)
      raise StepFailed, "Cannot verify default-branch generator configuration" unless result.determined?

      result.config
    end

    def generate_for_landing(entries, message, head)
      git = streaming_git
      chdir = workspace.path.to_s
      run_commands(entries.map(&:command))
      raise StepFailed, "Landing generator changed HEAD" unless git.run("rev-parse", "HEAD", chdir: chdir).strip == head

      changes = landing_changes(git)
      return if changes.empty?

      outputs = entries.flat_map(&:generates)
      unless changes.keys.all? { |path| RepositoryContent::Glob.match?(outputs, path) }
        raise StepFailed, "Landing generator changed an undeclared output"
      end

      # Already staged deletions no longer have a path in the index.
      paths = changes.reject { |_, status| status == "D " }.keys
      if paths.any?
        git.run("--literal-pathspecs", "add", "--pathspec-from-file=-", "--pathspec-file-nul",
          stdin_data: paths.join("\0") + "\0", chdir: chdir)
      end

      # Verify the exact tree to be committed, including any changes made
      # by filters during staging. A commit hook must not widen it later.
      tree = git.run("write-tree", chdir: chdir).strip
      staged = git.capture("diff", "--name-only", "--no-renames", "-z", head, tree, "--", chdir: chdir)
      unless staged.success? && !staged.stdout_truncated && staged.stdout.split("\0").all? { |path| changes.key?(path) }
        raise StepFailed, "Cannot verify staged landing generator outputs"
      end
      return if staged.stdout.empty?

      git.configure_author(BotIdentity.for(job), chdir: chdir)
      git.run("commit", "-m", message, chdir: chdir)
      committed = git.run("show", "-s", "--format=%T %P", "HEAD", chdir: chdir).strip
      raise StepFailed, "Landing commit differs from verified generator outputs" unless committed == "#{tree} #{head}"
    end

    # Read complete, unquoted paths including both sides of a rename. The
    # streaming runner's redacted output tail cannot serve as an allowlist.
    def landing_changes(git)
      result = git.capture("status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", chdir: workspace.path.to_s)
      raise StepFailed, "Cannot verify landing generator outputs" unless result.success? && !result.stdout_truncated

      result.stdout.split("\0").to_h { |row| [ row.byteslice(3..), row.byteslice(0, 2) ] }
    end

    def entries_for(config, files)
      generated = config&.generated

      case generated
      when false
        log("[generate] generated explicitly disabled in .syrus.yml")
        []
      when Array
        explicit_entries(generated, files)
      else
        []
      end
    end

    def explicit_entries(generated, files)
      generated.each_with_index.filter_map do |entry, index|
        if entry.codegen_ignore
          log("[generate] skipped #{entry.command.inspect} (codegen_ignore)")
          next
        end

        if files_match?(entry.sources, files)
          next if reusable_target_health?("//:generate/#{index}")

          entry
        else
          log("[generate] skipped #{entry.command.inspect} (no matching sources changed)")
          next
        end
      end
    end
  end
end
