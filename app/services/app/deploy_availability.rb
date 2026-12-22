module App
  # Shared "is a manual deploy even possible for this repository" check,
  # used by JobDetailPayload's can_deploy action flag, JobDeployController's
  # approval gate, and DeployContinuousTrigger's continuous-deploy check.
  # Reads `.syrus.yml`'s `deploy:` block from the repository's default
  # branch through RepositoryContent (RepoDefaultBranchSyrusYml) rather than shelling
  # out against the local bare clone: several of these call sites run on the
  # web tier, and web pods don't mount $SYRUS_DATA_ROOT (see "Deploy target"
  # in CLAUDE.md — "Web pods don't need this volume"). A local bare clone
  # never existing there made `File.directory?(clone_path)` always false, so
  # `allow_unapproved?` always answered `false` regardless of what
  # `.syrus.yml` actually configured. Mirrors the fix
  # RepositoryFeatureRecommendations already applied for its own
  # local-bare-clone reads.
  class DeployAvailability
    def self.configured?(repository, user: nil)
      deploy_config(repository, user: user).present?
    end

    def self.allow_unapproved?(repository, user: nil)
      deploy_config(repository, user: user)&.allow_unapproved || false
    end

    # Placement for the deploy Workflow when `deploy.capabilities` is declared,
    # as attributes `Workflows::Base` accepts as `planned_execution_requirements:`;
    # nil keeps the Job's own placement.
    def self.planned_execution_requirements(repository, user: nil)
      config = deploy_config(repository, user: user)
      capabilities = config&.capabilities || plan_capabilities(config&.plan)
      return nil if capabilities.nil? || capabilities.to_h.blank?

      PlannedExecutionRequirement.new(
        project_label: "Deploy",
        target_label: TargetGraph.root_label.to_s,
        capabilities: capabilities,
        source: "inferred"
      ).to_h
    end

    # A typed deploy declares its placement in its plan (for example `os: macos`);
    # an explicit `deploy.capabilities` still wins.
    def self.plan_capabilities(plan)
      raw = plan&.capabilities
      return nil if raw.blank?

      TargetGraph::ExecutionCapabilities.new(
        os: Array(raw["os"]), arch: Array(raw["arch"]), toolchain: Array(raw["toolchain"]), runtime: Array(raw["runtime"])
      )
    end

    def self.deploy_config(repository, user: nil)
      RepoDefaultBranchSyrusYml.new(repository: repository, user: user || repository.user).resolve.config&.deploy
    end
  end
end
