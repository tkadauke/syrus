class PlannedExecutionPlanner
  # Execution capabilities are declared, never guessed. Whoever creates the
  # work says where it has to run -- the proposing agent through
  # `planned_execution`, an operator through the API, or the repository through
  # `.syrus.yml` -- and anything undeclared runs on the Linux default.
  #
  # This used to infer them by matching a Job's title and body against keyword
  # lists, and that could not be made to work. A bug report filed from a phone
  # matched "iphone" inside a User-Agent. A Kotlin/JVM Job that said iOS was
  # "intentionally out of scope" matched on the sentence excluding it. Nothing
  # in the fleet advertises macOS, so each one blocked on `no_capable_worker`
  # and retried every couple of minutes indefinitely. Each round of teaching
  # the matcher a new exception produced a new escape, because a regex cannot
  # read intent. The matching is therefore gone rather than narrowed, and it
  # must not come back: a capability nobody declared is not a capability.
  def self.for_job(job)
    new(job).call
  end

  def initialize(job)
    @job = job
  end

  def call
    # The stored requirement is read, not freshly declared: a Job planned
    # before only `os` was permitted can still carry `arch`, and the strict
    # reader raised on it -- a bulk dashboard action that relaunched one such
    # Job returned 500 for the whole batch. The lenient reader drops the
    # retired keys, and assign_to then saves the cleaned requirement.
    existing = PlannedExecutionRequirement.from_stored_record(job)
    # Anything already carrying a non-default source was declared by someone --
    # the agent, an operator, or repository configuration -- and is authoritative.
    return existing unless existing.source == "defaulted"

    declared_repository_requirement || existing
  rescue ArgumentError, SyrusYml::ParseError
    raise
  rescue StandardError => e
    Rails.logger.warn("[PlannedExecutionPlanner] defaulting #{job.slug || "Job##{job.id}"}: #{e.class}: #{e.message}")
    PlannedExecutionRequirement.from_record(job)
  end

  private

  attr_reader :job

  # `.syrus.yml` project capabilities are the repository declaring what every
  # Job in it needs, so they apply without consulting the Job's text at all.
  #
  # Target and grade-step capabilities are deliberately not consulted: choosing
  # one of those for a particular Job meant matching the Job's prose against
  # the target's name, which is exactly the inference this class no longer
  # does. A Job that needs a specific target says so through
  # `planned_execution`.
  #
  # The stored source stays "inferred" for continuity with existing rows; it
  # means "derived from repository configuration", not derived from the text.
  def declared_repository_requirement
    loaded = branch_syrus_yml || RepoDefaultBranchSyrusYml.for_job(job)
    return nil unless loaded.loaded?

    project = loaded.config&.project
    return nil if project&.capabilities&.to_h.blank?

    PlannedExecutionRequirement.new(
      project_label: project.label.presence || project.id.presence || "Repository",
      target_label: TargetGraph.root_label.to_s,
      capabilities: project.capabilities,
      source: "inferred"
    )
  end

  # Once the Job's branch is published, the workflow workspace checks it out
  # and the prepare step runs that checkout's `.syrus.yml`, so placement has to
  # read the same file. A repository whose first Job is the one that adds
  # `.syrus.yml` declares its platform only on that branch: reading the
  # default branch alone left the follow-up on the Linux default while its
  # prepare ran macOS-only commands. A branch that is not published yet, or
  # has no parseable `.syrus.yml`, says nothing, and the default branch still
  # decides -- this only ever adds a declaration, never drops one.
  def branch_syrus_yml
    branch = job.branch_name
    return nil if branch.blank? || job.external_pr? || branch == job.repository&.default_branch

    content = RepositoryContent.for(job.repository, user: job.user)
    blob = content.read_if_present(content.resolve(branch), SyrusYml::CONFIG_FILE)
    return nil unless blob

    RepoDefaultBranchSyrusYml::Result.new(config: SyrusYml.new(blob.text).parse, source: ".syrus.yml", note: nil)
  rescue SyrusYml::ParseError, RepositoryContent::Error => e
    Rails.logger.info("[PlannedExecutionPlanner] no branch .syrus.yml for #{job.slug || "Job##{job.id}"}: #{e.class}: #{e.message}")
    nil
  end
end
