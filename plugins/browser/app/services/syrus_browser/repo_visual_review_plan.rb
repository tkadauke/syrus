# Resolves the optional visual_review loop configured in `.syrus.yml`,
# falling back to enabled (visual_review's always-on default) when the
# repository hasn't configured (or couldn't fetch) a visual_review block,
# or configured one without an explicit `enabled` key.
#
# Thin adapter over RepoDefaultBranchSyrusYml, which owns the actual GitHub
# fetch and SyrusYml parse (shared with RepoAdversarialReviewPlan,
# and RepoGradeLoopPlan so
# Workflows::Base resolves the repository's default-branch config once per
# workflow instantiation instead of each plan fetching it independently).
require "tmpdir"

class SyrusBrowser::RepoVisualReviewPlan
  PROJECT_PLAN_CACHE_TTL = 1.day

  Result = Data.define(:enabled, :rounds, :source, :note) do
    def enabled?
      enabled
    end
  end

  def self.for_job(job, loaded: RepoDefaultBranchSyrusYml.for_job(job))
    root_plan = from_syrus_yml(loaded)
    project_plan = from_default_branch_projects(job)
    return root_plan unless project_plan

    merge(root_plan, project_plan)
  end

  def self.from_syrus_yml(loaded)
    return instance_default(source: loaded.source, note: loaded.note) unless loaded.config

    review = loaded.config.visual_review
    return instance_default(source: loaded.source, note: "no visual_review configured") unless review

    enabled = review.enabled.nil? ? true : review.enabled
    Result.new(enabled: enabled, rounds: review.rounds, source: loaded.source, note: nil)
  end

  def self.instance_default(source:, note:)
    Result.new(enabled: true, rounds: 1, source: source, note: note)
  end

  def self.merge(root_plan, project_plan)
    enabled = root_plan.enabled? || project_plan.enabled?
    rounds = [ root_plan, project_plan ].select(&:enabled?).map(&:rounds).max || 1
    source = [ root_plan.source, project_plan.source ].compact_blank.uniq.join(", ")
    note = enabled ? nil : root_plan.note || project_plan.note

    Result.new(enabled: enabled, rounds: rounds, source: source, note: note)
  end

  def self.from_default_branch_projects(job)
    return nil unless job.respond_to?(:repository)

    repository = job.repository
    bare_clone_path = RepositoryBareClone.path_for(repository)
    return nil unless bare_clone_path.directory?

    commit = default_branch_commit(repository:, bare_clone_path:)
    attributes = Rails.cache.fetch(project_plan_cache_key(repository:, commit:), expires_in: PROJECT_PLAN_CACHE_TTL) do
      plan = compile_project_plan(bare_clone_path:, commit:)
      plan&.to_h
    end
    attributes && Result.new(**attributes.symbolize_keys)
  rescue StandardError => e
    Rails.logger.warn("[RepoVisualReviewPlan] project visual_review unavailable for #{job.try(:slug) || job.inspect}: #{e.class}: #{e.message}")
    nil
  end

  def self.default_branch_commit(repository:, bare_clone_path:)
    GitRunner.new.run(
      "--git-dir", bare_clone_path.to_s,
      "rev-parse", "refs/heads/#{repository.default_branch}^{commit}",
      chdir: bare_clone_path.dirname.to_s
    ).strip
  end

  def self.compile_project_plan(bare_clone_path:, commit:)
    Dir.mktmpdir("syrus-visual-review-plan") do |dir|
      checkout_config_files(bare_clone_path:, commit:, destination: dir)
      graph = Syrus::Host::TargetGraphCompiler.compile(Pathname.new(dir))
      enabled_project_rounds = graph.projects.values
        .reject(&:root?)
        .select(&:preview)
        .filter_map { |project| rounds_for_enabled_project(project) }
      next nil if enabled_project_rounds.empty?

      Result.new(enabled: true, rounds: enabled_project_rounds.max, source: "project .syrus.yml", note: nil)
    end
  end

  def self.project_plan_cache_key(repository:, commit:)
    "syrus:browser:repo_visual_review_plan:v1:#{repository.id}:#{commit}"
  end

  def self.checkout_config_files(bare_clone_path:, commit:, destination:)
    git = GitRunner.new
    paths = git.run(
      "--git-dir", bare_clone_path.to_s,
      "ls-tree", "-r", "-z", "--name-only", commit,
      chdir: destination
    ).split("\0").select { |path| File.basename(path) == SyrusYml::CONFIG_FILE }
    return if paths.empty?

    git.run(
      "--git-dir", bare_clone_path.to_s,
      "--work-tree", destination,
      "checkout", "-f", commit, "--", *paths,
      chdir: destination
    )
  end

  def self.rounds_for_enabled_project(project)
    config = project.visual_review
    enabled = config&.enabled.nil? ? true : config.enabled
    return nil unless enabled

    config&.rounds || 1
  end
end
