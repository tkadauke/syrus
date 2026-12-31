require "yaml"
require "set"

class SyrusYml
  CONFIG_FILE = ".syrus.yml".freeze
  MAX_CONFIG_BYTES = 1.megabyte
  DEFAULT_GRADE_TIMEOUT_MINUTES = 15
  # Was 60; this repo's own .syrus.yml declares timeout_minutes: 75 for the
  # rspec grader (serial suite growth), but the old ceiling silently clamped
  # that back down to 60 and produced spurious exit-124 timeouts with 0
  # actual failures. Keep this above the largest legitimate timeout_minutes
  # in use.
  MAX_GRADE_TIMEOUT_MINUTES = 150
  MIN_GRADE_MAX_ITERATIONS = 1
  MAX_GRADE_MAX_ITERATIONS = 10
  MIN_ADVERSARIAL_REVIEW_ROUNDS = 0
  MAX_ADVERSARIAL_REVIEW_ROUNDS = 10
  MIN_SECURITY_REVIEW_ROUNDS = 0
  MAX_SECURITY_REVIEW_ROUNDS = 10
  MIN_VISUAL_REVIEW_ROUNDS = 0
  MAX_VISUAL_REVIEW_ROUNDS = 10
  DEFAULT_VISUAL_REVIEW_ROUNDS = 1
  GRADE_NAME_PATTERN = /\A[A-Za-z0-9][A-Za-z0-9-]*\z/
  GRADE_FAILURE_POLICIES = %w[strict allow_inherited].freeze
  DEFAULT_GRADE_FAILURE_POLICY = "strict".freeze
  # A grader with no explicit `phases:` opts into review/landing/ci by
  # default (unchanged, backward-compatible behavior) but never into
  # promotion — that phase only runs graders that explicitly ask for it
  # (`phases: [promotion]`), the same "safe default, explicit opt-in"
  # posture `formatters:`/`generated:`/`deploy:` already use elsewhere in
  # this file. Otherwise every existing grader in a repository with no
  # promotion config would silently start running during promotions too.
  DEFAULT_GRADE_PHASES = %w[review landing ci].freeze


  DEPLOY_MODES = %w[manual continuous].freeze
  # What may start a `continuous` deploy: Syrus's own landings, and/or a
  # default-branch push made outside Syrus.
  DEPLOY_TRIGGERS = %w[syrus_landing push].freeze
  DEFAULT_DEPLOY_TRIGGERS = %w[syrus_landing].freeze
  DEFAULT_DEPLOY_MODE = "manual".freeze

  DELIVERY_NAME_PATTERN = /\A[A-Za-z0-9_]+\z/
  DEFAULT_DELIVERY_TRACK_NAME = "default".freeze
  DEFAULT_DELIVERY_REVIEW_PHASE = "review".freeze
  DEFAULT_DELIVERY_LANDING_PHASE = "landing".freeze
  DEFAULT_DELIVERY_CI_FAILURE_PHASE = "ci".freeze
  DEFAULT_DELIVERY_BRANCH_HEALTH_PHASE = "ci".freeze
  DELIVERY_PROMOTION_MODES = %w[direct auto_pr manual_pr].freeze
  DEFAULT_DELIVERY_PROMOTION_MODE = "auto_pr".freeze
  DELIVERY_HOTFIX_SYNC_MODES = %w[auto auto_pr manual_pr].freeze
  DEFAULT_DELIVERY_HOTFIX_SYNC_MODE = "auto".freeze
  DELIVERY_HOTFIX_SYNC_DIRECTIONS = %w[release_to_development].freeze
  DEFAULT_DELIVERY_HOTFIX_SYNC_DIRECTION = "release_to_development".freeze
  DELIVERY_UPSTREAM_EXPORT_MODES = %w[per_job_pr branch_pr].freeze
  DEFAULT_DELIVERY_UPSTREAM_EXPORT_MODE = "per_job_pr".freeze
  DELIVERY_REF_MOVEMENT_MODES = %w[direct auto_pr manual_pr].freeze

  EXTERNAL_PR_PROVENANCE_KINDS = %w[external_unknown syrus_job_export syrus_branch_export].freeze
  DEFAULT_EXTERNAL_PR_UNKNOWN_ACTION = "review_and_grade".freeze
  DEFAULT_EXTERNAL_PR_JOB_EXPORT_ACTION = "attach_or_create_job".freeze
  DEFAULT_EXTERNAL_PR_BRANCH_EXPORT_ACTION = "create_epic".freeze
  # Bot-authored external PRs (Dependabot, Renovate, other GitHub Apps) never
  # act on review feedback, so waiting for their author dead-ends. See
  # ExternalPrBotPolicy.
  EXTERNAL_BOT_PR_REVIEW_FEEDBACK_ACTIONS = %w[repair wait].freeze
  EXTERNAL_BOT_PR_STALE_ACTIONS = %w[refresh close wait].freeze
  DEFAULT_EXTERNAL_BOT_PR_REVIEW_FEEDBACK_ACTION = "repair".freeze
  DEFAULT_EXTERNAL_BOT_PR_STALE_ACTION = "refresh".freeze
  DEFAULT_EXTERNAL_BOT_PR_MAX_AGE_DAYS = 30

  ParseError = Class.new(StandardError)
  ConfigError = Class.new(ParseError)

  DEPLOYMENT_STAGE_NAME_PATTERN = /\A[A-Za-z0-9_]+\z/
  DEPLOYMENT_STAGE_SCOPES = %w[repository].freeze
  DEFAULT_DEPLOYMENT_STAGE_SCOPE = "repository".freeze
  CREDENTIAL_TYPE_NAME_PATTERN = Syrus::PluginRegistry.credential_type_name_pattern
  SECRET_KEY_PATTERN = /(?:secret|token|password|passphrase|private[_-]?key|client[_-]?key|credential|auth)/i
  SCRIPT_CREDENTIAL_HANDLE_SECRET_PATTERN = /(?:-----BEGIN [A-Z ]*PRIVATE KEY-----|[A-Za-z0-9_+\/=-]{40,})/

  # Charset for an explicit `project.id` -- matches TargetGraph::Project::ID_PATTERN
  # and TargetGraph::Label::SEGMENT_PATTERN so a validly-parsed id can never
  # fail graph construction on charset grounds; TargetGraph::Compiler still
  # owns cross-file uniqueness, which a single file's parse can't know about.
  PROJECT_ID_PATTERN = /\A[A-Za-z0-9_-]+\z/
  TARGET_KINDS = %w[default library binary application formatter builder grader prepare generator repo_check].freeze
  TARGET_GRAPH_IMPORT_FAILURE_POLICIES = %w[strict warn].freeze

  Config = Data.define(:prepare, :grade, :hooks, :adversarial_review, :security_review, :review_notes, :agent_insight, :formatters, :generated, :deployment_stages, :preview, :visual_review, :deploy, :delivery, :raw_delivery, :approval, :external_prs, :merge_train, :project, :targets, :target_graph, :scripts, :plugin_configurations) do
    def initialize(security_review: nil, plugin_configurations: PluginRepositoryConfiguration::Set.new, **rest)
      super(security_review: security_review, plugin_configurations: plugin_configurations, **rest)
    end
  end
  DeploymentStage = Data.define(:name, :label, :tag, :tag_pattern) do
    def scope = DEFAULT_DEPLOYMENT_STAGE_SCOPE
  end
  # `run` is a required shell command — a `deploy:` block with no `run` is a
  # parse error, not a silent no-op, since (unlike `prepare`) there is no
  # auto-detected fallback for a deploy command. `mode` is `"manual"`
  # (default, launched on demand via the Job's Deploy action) or
  # `"continuous"` (auto-triggered after a landing Workflow succeeds).
  # `min_interval_minutes` throttles continuous-mode and repository-level
  # deploy admission (not the Job-level manual Deploy action); parsed here as a plain positive integer, not a
  # duration string, matching `timeout_minutes`/`hitmap_ttl_days` elsewhere
  # in this file.
  DEFAULT_DEPLOY_TIMEOUT_MINUTES = 15
  #
  # `capabilities` (`os` only, same shape and validation as
  # `project.capabilities`) declares where the deploy Workflow runs, overriding
  # the Job's own placement for that Workflow only. nil keeps the Job's placement.
  #
  # A deploy may instead name a plugin-provided `type:` (see
  # `ecosystem.deploy_types`); `run` is then the script core derived from the
  # type's expansion and `plan` is that expansion's data (placement,
  # timeout, credential handles, outputs) for the layers that apply it.
  # Untyped deploys have `type` and `plan` nil.
  DeployConfig = Data.define(:mode, :run, :allow_unapproved, :min_interval_minutes, :timeout_minutes, :capabilities, :type, :plan, :credentials, :triggers) do
    def initialize(capabilities: nil, type: nil, plan: nil, credentials: [], triggers: DEFAULT_DEPLOY_TRIGGERS, **rest)
      super(capabilities: capabilities, type: type, plan: plan, credentials: credentials, triggers: triggers, **rest)
    end

    def trigger?(name) = mode == "continuous" && triggers.include?(name.to_s)
  end
  # One credential-store handle leased for the deploy command. Same
  # declaration shape as a script's credential, with exactly one
  # materialization target: `env` (value as an ENV var) or `file_env` (path to
  # a temporary 0600 file, exported as an ENV var).
  DeployCredentialRequirement = Data.define(:name, :credential, :type, :env, :file_env, :purpose, :tool, :target)
  DEPLOY_ENV_NAME_PATTERN = /\A[A-Z_][A-Z0-9_]*\z/
  # Modeled on docs/plans/complete/delivery-tracks-and-promotion.md. `delivery:` is
  # optional the same way `deploy:`/`formatters:`/`generated:` are: absence
  # means "current behavior," never a parse error.
  #
  # `Config#raw_delivery` is exactly what `.syrus.yml` declared (nil when the
  # `delivery:` key is absent entirely) — kept for display/debugging so an
  # operator can see the repository's literal config. `Config#delivery` is
  # always present and normalized per the plan's "Backward Compatibility And
  # Defaults" section, so runtime code never has to branch on "missing
  # delivery block." One thing normalization can NOT do here: resolve a
  # track's blank `branch` to the repository's default branch, because
  # `SyrusYml` only ever sees file content, never a `Repository`. A blank
  # `DeliveryTrack#branch` means "use `Repository#default_branch`" and is
  # resolved by `DeliveryPolicy`, which does have repository context.
  DeliveryTrack = Data.define(:name, :branch, :review_grade_phase, :landing_grade_phase, :ci_failure_grade_phase, :branch_health_grade_phase, :after_landing_sync_to)
  DeliveryPromotionConfig = Data.define(:enabled, :mode, :approval_required, :grade_phases, :repair_skill)
  DeliveryHotfixSyncConfig = Data.define(:enabled, :direction, :mode, :grade_phases, :repair_skill)
  DeliveryUpstreamExportConfig = Data.define(:enabled, :mode, :after_local_approval, :target)
  # `kind` names what `source`/`target` resolve to (`job_branch`, `track`,
  # `branch`, `upstream_intake`, ...); `name` is the track/branch name when
  # `kind` needs one (e.g. `{ kind: track, name: default }`) and is nil
  # otherwise. Not enum-checked: the plan's own "Later Additions" section
  # expects new kinds (versioned release branches, patch-queue transports)
  # without a parser change.
  DeliveryRefEndpoint = Data.define(:kind, :name)
  DeliveryRefMovementAction = Data.define(:name, :enabled, :source, :target, :mode, :grade_phases)
  DeliveryConfig = Data.define(:tracks, :promotion, :hotfix_sync, :upstream_export, :ref_movement_actions)
  # Modeled on docs/plans/complete/delivery-tracks-and-promotion.md Story 7 (owner +
  # peer local approval, optional promotion maintainer approval). Unlike
  # `Config#delivery`, `Config#approval` is left nil when the `approval:` key
  # is absent -- there is no normalized always-present shape here, because
  # "no `approval:` section" is itself a meaningful signal: it means "use the
  # repository's existing `review_policy` behavior" (see `DeliveryPolicy`),
  # not "use some default owner/peer_count combination." `owner_required`
  # and `peer_count` are individually nilable too, so a config that sets only
  # one of `approval.job.required.owner` / `.peer_count` doesn't silently
  # zero out the other.
  ApprovalConfig = Data.define(:job, :promotion)
  ApprovalJobConfig = Data.define(:owner_required, :peer_count)
  ApprovalPromotionConfig = Data.define(:maintainer_count)
  # Modeled on docs/plans/complete/delivery-tracks-and-promotion.md Story 10 (PR
  # ingestion classification). Like `Config#approval`, `Config#external_prs`
  # is left nil when the `external_prs:` key is absent — absence means
  # "classify nothing; every ingested PR stays `external_unknown`," the exact
  # behavior `Workflows::ExternalPrIngest` already had before this
  # classification existed. `ingest.enabled` is the actual behavior switch
  # (`PrProvenanceClassifier` short-circuits to `external_unknown` unless
  # it's true); `unknown`/`syrus_job_export`/`syrus_branch_export` are
  # free-form action-name strings, parsed and defaulted from the plan's
  # Story 10 example but not branched on yet — today there is exactly one
  # implemented ingestion behavior per classification
  # (`ExternalPrIngestions::Base.for`), so these exist for
  # documentation/audit parity with the plan rather than to select between
  # multiple real behaviors.
  ExternalPrsConfig = Data.define(:ingest, :bot_prs) do
    def initialize(ingest:, bot_prs: nil)
      super(ingest: ingest, bot_prs: bot_prs || SyrusYml::ExternalBotPrsConfig.default)
    end
  end
  # `max_age_days` / `max_commits_behind` of 0 (or nil) disable that
  # staleness signal.
  ExternalBotPrsConfig = Data.define(:review_feedback, :stale_action, :max_age_days, :max_commits_behind) do
    def self.default
      new(
        review_feedback: SyrusYml::DEFAULT_EXTERNAL_BOT_PR_REVIEW_FEEDBACK_ACTION,
        stale_action: SyrusYml::DEFAULT_EXTERNAL_BOT_PR_STALE_ACTION,
        max_age_days: SyrusYml::DEFAULT_EXTERNAL_BOT_PR_MAX_AGE_DAYS,
        max_commits_behind: nil
      )
    end

    def repair? = review_feedback == "repair"
  end
  ExternalPrsIngestConfig = Data.define(:enabled, :unknown, :syrus_job_export, :syrus_branch_export)
  MergeTrainConfig = Data.define(:failure_policy, :failure_rungs)
  ScriptConfig = Data.define(:name, :command, :description, :credentials, :allow_agent_invocation)
  ScriptCredentialRequirement = Data.define(:name, :credential, :type, :wrapper, :env, :purpose, :tool, :target)
  GradeConfig = Data.define(:max_iterations, :failures, :steps, :rerun_only_failed)
  # `ci` is accepted for compatibility: RepoGradePlan expands legacy `ci:`
  # into a synthetic `*-ci` grader in the `ci` phase. Runtime grading
  # otherwise selects configured grader entries by `phases`.
  BaseRetry = Data.define(:strategy, :command)
  # `display_name` is the optional operator-facing UI label, kept distinct
  # from `name` (the stable machine identity used in target labels and
  # `//...:grade/...` references). A manual/custom grader may set it
  # explicitly in `.syrus.yml`; a plugin-defined grader type (rspec, vitest,
  # ...) synthesizes one automatically per generated mode. Display precedence
  # (see App::JobDetailPayload::WorkflowSerializers#grader_display_name) is:
  # explicit `display_name` > plugin/type-generated `display_name` >
  # humanized `name` > raw `name`.
  #
  # `resources` is a GraderResourceRequest and is deliberately absent from the
  # grader fingerprint (GraderConclusionCache.fingerprint_for_graders): it
  # changes how fast a grader runs, never what it asserts, so hashing it would
  # discard cached green grades on a parallelism tweak. That is also why it is
  # a field of its own rather than a `metadata` key, which *is* hashed.
  GradeStep = Data.define(:name, :display_name, :run, :ci, :phases, :description, :required, :timeout_minutes, :when_files_changed, :junit_output, :failures, :base_retry, :deps, :metadata, :capabilities, :resources) do
    def initialize(
      name:, run:, ci:, phases:, description:, required:, timeout_minutes:,
      when_files_changed:, junit_output:, failures:, base_retry:, deps:, display_name: nil, metadata: {}, capabilities: nil,
      resources: nil
    )
      raise ArgumentError, "metadata must be a Hash" unless metadata.is_a?(Hash)

      super(
        name: name,
        display_name: display_name.to_s.strip.presence,
        run: run,
        ci: ci,
        phases: phases,
        description: description,
        required: required,
        timeout_minutes: timeout_minutes,
        when_files_changed: when_files_changed,
        junit_output: junit_output,
        failures: failures,
        base_retry: base_retry,
        deps: deps,
        metadata: metadata.deep_stringify_keys,
        capabilities: capabilities,
        resources: resources
      )
    end
  end
  # Deterministic, in-place, semantics-preserving cosmetic passes (safe
  # autocorrect only). `files` are the globs this formatter owns — both its
  # target set and its self-gate (empty slice of the diff → no-op).
  #
  # `Config#formatters` is tri-state: `nil` when the `formatters:` key is
  # absent (Steps::Format runs no formatting at all — the safe default),
  # `false` when explicitly disabled (`formatters: false`/`off` — no
  # formatting at all, including plugin defaults), or an `Array` of
  # `FormatterStep` when explicitly configured — an empty `Array`
  # (`formatters: []`) is the opt-in signal for Steps::Format to fall back
  # to plugin-provided `:autofix_command` defaults, while a populated
  # `Array` runs those explicit commands instead.
  FormatterStep = Data.define(:command, :files, :deps)
  # Deterministic codegen: derives checked-in `generates` outputs from `sources`
  # inputs. `codegen_ignore` marks an output committed for human reasons but
  # exempt from the `regen == committed` assertion (non-deterministic generator,
  # e.g. schema.rb across SQLite/MySQL) — grader-validated, not diff-validated;
  # Steps::Generate also skips running these entries itself, since forcing a
  # non-deterministic regen and committing the result would introduce
  # environment-specific noise rather than fix anything.
  #
  # `Config#generated` follows the same tri-state as `formatters` above:
  # `nil` when absent (Steps::Generate no-ops — there is no plugin-provided
  # codegen default), `false` when explicitly disabled, or an `Array` of
  # `GeneratedStep` when explicitly configured.
  GeneratedStep = Data.define(:command, :sources, :generates, :codegen_ignore, :deps)
  HooksConfig = Data.define(:post_checkout)
  # Explicit `project:` block (DOC-20 "Explicit Projects"). Every field is
  # optional -- a `.syrus.yml` with no `project:` key keeps compiling into
  # TargetGraph::Compiler's implicit project (the root `//:repo` project for
  # the root file, or a directory-derived project for a nested file)
  # unchanged. `id`, when given, overrides that implicit id; `label` and
  # `kind` are cosmetic/operator-facing; `path` overrides the project's
  # default scope metadata (the directory containing this file). What "root"
  # means and whether a given `id`/`path` is legal there is TargetGraph::Compiler's
  # call, not this parser's -- SyrusYml only sees one file's content, never
  # its position in the repository.
  ProjectConfig = Data.define(:id, :label, :kind, :path, :capabilities) do
    def initialize(capabilities: nil, **rest)
      super(capabilities: capabilities, **rest)
    end
  end
  TargetConfig = Data.define(:name, :kind, :command, :sources, :deps, :phases, :required, :timeout_minutes, :metadata, :capabilities) do
    def initialize(capabilities: nil, **rest)
      super(capabilities: capabilities, **rest)
    end
  end
  TargetGraphConfig = Data.define(:imports)
  TargetGraphImportConfig = Data.define(:provider, :failures, :config)
  PreviewConfig = Data.define(:start, :setup, :seed, :health_check, :health_check_timeout_seconds, :logs, :env, :unset_env) do
    def initialize(health_check_timeout_seconds: nil, **rest)
      super(health_check_timeout_seconds: health_check_timeout_seconds, **rest)
    end
  end
  AdversarialReviewConfig = Data.define(:rounds, :criteria, :required)
  SecurityReviewConfig = Data.define(:rounds, :criteria, :required)
  ReviewNotesConfig = Data.define(:criteria, :low_signal)
  VisualReviewEnvironmentCommand = Data.define(:argv, :inputs, :allow_output)
  VisualReviewEnvironment = Data.define(:static, :command)
  VisualReviewRuntimeTarget = Data.define(
    :name, :provider, :launch, :build, :dimensions, :review_notes,
    :when_files_changed, :captures, :environment
  )
  VisualReviewConfig = Data.define(:enabled, :rounds, :when_files_changed, :seed_notes, :required, :targets) do
    def initialize(targets: [], **attributes)
      super(targets: targets, **attributes)
    end
  end
  AgentInsightConfig = Data.define(:prepare)
  def self.load_file(path, project_path: nil)
    path = Pathname.new(path)
    new(path.read, project_path: project_path, workspace_root: workspace_root_for(path, project_path)).parse
  end

  # The repository checkout a config file was read from: its directory, minus
  # the declaring project's path for a nested config. Typed grader providers
  # get it so they can read build files the repository declares (a Go module's
  # `replace` directives, for one). A path that does not end in the project
  # path yields nil rather than a guess.
  def self.workspace_root_for(config_path, project_path)
    directory = Pathname.new(config_path).dirname
    project = project_path.to_s.strip.delete_suffix("/")
    return directory if project.empty?

    components = Pathname.new(project).each_filename.to_a
    return nil unless directory.each_filename.to_a.last(components.size) == components

    components.size.times.reduce(directory) { |dir, _| dir.dirname }
  end

  def self.load_repo(workspace_path, project_path: nil)
    load_file(Pathname.new(workspace_path).join(CONFIG_FILE), project_path: project_path)
  end

  def initialize(contents, project_path: nil, workspace_root: nil)
    @contents = contents
    @project_path = project_path.to_s.strip.presence
    @workspace_root = workspace_root
  end

  def parse
    if @contents.bytesize > MAX_CONFIG_BYTES
      raise ParseError, ".syrus.yml exceeds the maximum size of #{MAX_CONFIG_BYTES} bytes"
    end

    raw = YAML.safe_load(@contents, aliases: false) || {}
    raise ParseError, ".syrus.yml must be a mapping" unless raw.is_a?(Hash)

    grade = parse_grade(raw["grade"])
    raw_delivery = parse_delivery(raw["delivery"])
    plugin_configurations = PluginRepositoryConfiguration.parse(raw, scope: @project_path ? "project" : "root")
    validate_delivery_grade_phases!(raw["delivery"], raw_delivery, grade)

    Config.new(
      prepare: raw["prepare"],
      grade: grade,
      hooks: parse_hooks(raw["hooks"]),
      adversarial_review: parse_adversarial_review(raw["adversarial_review"]),
      security_review: parse_security_review(raw["security_review"]),
      review_notes: parse_review_notes(raw["review_notes"]),
      agent_insight: parse_agent_insight(raw["agent_insight"]),
      formatters: parse_formatters(raw["formatters"]),
      generated: parse_generated(raw["generated"]),
      deployment_stages: parse_deployment_stages(raw["deployment_stages"]),
      preview: parse_preview(raw["preview"]),
      visual_review: parse_visual_review(raw["visual_review"]),
      deploy: parse_deploy(raw["deploy"]),
      delivery: normalize_delivery(raw_delivery),
      raw_delivery: raw_delivery,
      approval: parse_approval(raw["approval"]),
      external_prs: parse_external_prs(raw["external_prs"]),
      merge_train: parse_merge_train(raw["merge_train"]),
      project: parse_project(raw["project"]),
      targets: parse_targets(raw["targets"]),
      target_graph: parse_target_graph(raw["target_graph"]),
      scripts: parse_scripts(raw["scripts"]),
      plugin_configurations: plugin_configurations
    )
  rescue Psych::Exception => e
    raise ParseError, "YAML parse error: #{e.message}"
  end

  private

  def parse_agent_insight(raw)
    return nil if raw.nil?
    raise ParseError, "agent_insight: must be a mapping" unless raw.is_a?(Hash)

    AgentInsightConfig.new(
      prepare: ActiveModel::Type::Boolean.new.cast(raw["prepare"])
    )
  end

  def parse_formatters(raw)
    return nil if raw.nil?
    return false if raw == false

    raise ParseError, "formatters: must be an array, or false/off to disable" unless raw.is_a?(Array)

    raw.each_with_index.map do |item, index|
      label = "formatters[#{index}]"
      raise ParseError, "#{label}: must be a mapping" unless item.is_a?(Hash)

      command = item["command"].to_s.strip
      raise ParseError, "#{label}.command: is required" if command.empty?

      FormatterStep.new(
        command: command,
        files: parse_globs(item["files"], "#{label}.files", required: true),
        deps: parse_dependency_refs(item["deps"] || item["dependencies"], "#{label}.deps")
      )
    end
  end

  def parse_generated(raw)
    return nil if raw.nil?
    return false if raw == false

    raise ParseError, "generated: must be an array, or false/off to disable" unless raw.is_a?(Array)

    raw.each_with_index.map do |item, index|
      label = "generated[#{index}]"
      raise ParseError, "#{label}: must be a mapping" unless item.is_a?(Hash)

      command = item["command"].to_s.strip
      raise ParseError, "#{label}.command: is required" if command.empty?

      GeneratedStep.new(
        command: command,
        sources: parse_globs(item["sources"], "#{label}.sources", required: false),
        generates: parse_globs(item["generates"], "#{label}.generates", required: true),
        codegen_ignore: item.key?("codegen_ignore") ? ActiveModel::Type::Boolean.new.cast(item["codegen_ignore"]) : false,
        deps: parse_dependency_refs(item["deps"] || item["dependencies"], "#{label}.deps")
      )
    end
  end

  # Normalizes a glob field that accepts either a single string or an array of
  # strings into a clean array of non-empty patterns.
  def parse_globs(raw, label, required:)
    globs =
      case raw
      when nil then []
      when String then [ raw ]
      when Array then raw
      else raise ParseError, "#{label}: must be a glob string or an array of globs"
      end

    globs = globs.map { |g| g.to_s.strip }.reject(&:empty?)
    raise ParseError, "#{label}: is required" if required && globs.empty?

    globs
  end

  def parse_adversarial_review(raw)
    return nil if raw.nil?
    raise ParseError, "adversarial_review: must be a mapping" unless raw.is_a?(Hash)

    unless raw.key?("rounds")
      raise ParseError, "adversarial_review.rounds: is required"
    end

    AdversarialReviewConfig.new(
      rounds: parse_adversarial_review_rounds(raw["rounds"]),
      criteria: parse_adversarial_review_criteria(raw["criteria"]),
      required: ActiveModel::Type::Boolean.new.cast(raw["required"]) || false
    )
  end

  def parse_security_review(raw)
    return nil if raw.nil?
    raise ParseError, "security_review: must be a mapping" unless raw.is_a?(Hash)
    raise ParseError, "security_review.rounds: is required" unless raw.key?("rounds")

    rounds = Integer(raw["rounds"])
    clamped = rounds.clamp(MIN_SECURITY_REVIEW_ROUNDS, MAX_SECURITY_REVIEW_ROUNDS)
    if clamped != rounds
      Rails.logger.warn("[SyrusYml] security_review.rounds #{rounds} outside #{MIN_SECURITY_REVIEW_ROUNDS}..#{MAX_SECURITY_REVIEW_ROUNDS}; clamping")
    end

    SecurityReviewConfig.new(
      rounds: clamped,
      criteria: parse_string_array(raw["criteria"], "security_review.criteria"),
      required: ActiveModel::Type::Boolean.new.cast(raw["required"]) || false
    )
  rescue ArgumentError, TypeError
    raise ParseError, "security_review.rounds: must be an integer"
  end

  def parse_review_notes(raw)
    return nil if raw.nil?
    raise ParseError, "review_notes: must be a mapping" unless raw.is_a?(Hash)

    ReviewNotesConfig.new(
      criteria: parse_string_array(raw["criteria"], "review_notes.criteria"),
      low_signal: parse_string_array(raw["low_signal"], "review_notes.low_signal")
    )
  end

  # Visual review is on by default at the instance level;
  # a repository opts out (or overrides rounds/files/seed notes) per repo via this block.
  def parse_visual_review(raw)
    return nil if raw.nil?
    raise ParseError, "visual_review: must be a mapping" unless raw.is_a?(Hash)

    when_files_changed = raw["when_files_changed"]
    if !when_files_changed.nil?
      raise ParseError, "visual_review.when_files_changed: must be an array" unless when_files_changed.is_a?(Array)
      when_files_changed = when_files_changed.map { |p| p.to_s.strip }.reject(&:empty?)
    end

    VisualReviewConfig.new(
      # No `|| false` here on purpose: nil (the `enabled` key omitted, or
      # explicitly set to `null`/blank) must stay nil so callers can
      # distinguish "not specified — defer to the always-on instance default"
      # from an explicit `enabled: false` repo override. Any other present
      # value is cast to a real boolean by ActiveModel::Type::Boolean (only
      # its recognized false-spellings — "false", "0", "f", etc. — cast to
      # false; every other non-blank value, including unrecognized strings,
      # casts to true).
      enabled: ActiveModel::Type::Boolean.new.cast(raw["enabled"]),
      rounds: parse_visual_review_rounds(raw["rounds"]),
      when_files_changed: when_files_changed,
      seed_notes: raw["seed_notes"].to_s.strip.presence,
      required: ActiveModel::Type::Boolean.new.cast(raw["required"]) || false,
      targets: parse_visual_review_targets(raw["targets"])
    )
  end

  def parse_visual_review_targets(raw)
    return [] if raw.nil?
    raise ParseError, "visual_review.targets: must be an array" unless raw.is_a?(Array)

    raw.each_with_index.map do |target, index|
      label = "visual_review.targets[#{index}]"
      raise ParseError, "#{label}: must be a mapping" unless target.is_a?(Hash)

      provider = target["provider"].to_s.strip
      raise ParseError, "#{label}.provider: is required" if provider.empty?

      dimensions = target["dimensions"]
      if dimensions.present?
        raise ParseError, "#{label}.dimensions: must be a mapping" unless dimensions.is_a?(Hash)
        dimensions = dimensions.to_h.transform_keys(&:to_s)
        unless dimensions.values.all? { |value| Integer(value, exception: false)&.positive? }
          raise ParseError, "#{label}.dimensions: values must be positive integers"
        end
      end

      VisualReviewRuntimeTarget.new(
        name: target["name"].to_s.strip.presence || provider,
        provider: provider,
        launch: parse_visual_review_target_options(target["launch"], "#{label}.launch"),
        build: parse_visual_review_target_options(target["build"], "#{label}.build"),
        dimensions: dimensions,
        review_notes: target["review_notes"].to_s.strip.presence,
        when_files_changed: parse_string_array(target["when_files_changed"], "#{label}.when_files_changed"),
        captures: parse_string_array(target["captures"], "#{label}.captures"),
        environment: parse_visual_review_environment(target["environment"], "#{label}.environment")
      )
    end
  end

  VISUAL_REVIEW_ENV_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/
  VISUAL_REVIEW_FORBIDDEN_ENV = %w[
    PATH HOME SHELL BASH_ENV ENV CDPATH GLOBIGNORE IFS BASHOPTS SHELLOPTS
    PROMPT_COMMAND PS4 ZDOTDIR INPUTRC GIT_ASKPASS SSH_ASKPASS
    LD_PRELOAD LD_LIBRARY_PATH DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH
    RUBYOPT RUBYLIB GEM_HOME GEM_PATH BUNDLE_GEMFILE
    PYTHONPATH PYTHONHOME PYTHONINSPECT NODE_OPTIONS PERL5OPT PERL5LIB LUA_INIT
    JAVA_TOOL_OPTIONS _JAVA_OPTIONS CLASSPATH RUSTC_WRAPPER
  ].freeze

  def parse_visual_review_environment(raw, label)
    return nil if raw.nil?
    raise ParseError, "#{label}: must be a mapping" unless raw.is_a?(Hash)

    static = raw.fetch("static", {})
    raise ParseError, "#{label}.static: must be a mapping" unless static.is_a?(Hash)
    static = static.each_with_object({}) do |(name, value), result|
      name = name.to_s
      validate_visual_review_env_name!(name, "#{label}.static")
      unless value.is_a?(String) || value.is_a?(Numeric) || value == true || value == false
        raise ParseError, "#{label}.static.#{name}: must be a scalar string, number, or boolean"
      end
      raise ParseError, "#{label}.static.#{name}: must not contain NUL" if value.to_s.include?("\0")
      result[name] = value.to_s
    end

    command_raw = raw["command"]
    command = if command_raw.nil?
      nil
    else
      raise ParseError, "#{label}.command: must be a mapping" unless command_raw.is_a?(Hash)
      argv = command_raw["argv"]
      unless argv.is_a?(Array) && argv.any? && argv.all? { |value| value.is_a?(String) && value.present? && !value.include?("\0") }
        raise ParseError, "#{label}.command.argv: must be a non-empty array of non-empty strings without NUL"
      end
      inputs = parse_string_array(command_raw["inputs"], "#{label}.command.inputs")
      allow_output = parse_string_array(command_raw["allow_output"], "#{label}.command.allow_output")
      raise ParseError, "#{label}.command.inputs: contains duplicate names" unless inputs.uniq.length == inputs.length
      raise ParseError, "#{label}.command.allow_output: contains duplicate names" unless allow_output.uniq.length == allow_output.length
      allow_output.each { |name| validate_visual_review_env_name!(name, "#{label}.command.allow_output") }
      VisualReviewEnvironmentCommand.new(argv: argv, inputs: inputs, allow_output: allow_output)
    end

    VisualReviewEnvironment.new(static: static.freeze, command: command)
  end

  def validate_visual_review_env_name!(name, label)
    raise ParseError, "#{label}: invalid environment variable name #{name.inspect}" unless VISUAL_REVIEW_ENV_NAME.match?(name)
    if VISUAL_REVIEW_FORBIDDEN_ENV.include?(name)
      raise ParseError, "#{label}: environment variable #{name} is forbidden for process safety"
    end
  end

  def parse_visual_review_target_options(raw, label)
    return {} if raw.nil?
    raise ParseError, "#{label}: must be a mapping" unless raw.is_a?(Hash)

    raw.deep_stringify_keys
  end

  def parse_visual_review_rounds(raw)
    return DEFAULT_VISUAL_REVIEW_ROUNDS if raw.nil?

    rounds = Integer(raw)
    clamped = rounds.clamp(MIN_VISUAL_REVIEW_ROUNDS, MAX_VISUAL_REVIEW_ROUNDS)
    if clamped != rounds
      Rails.logger.warn("[SyrusYml] visual_review.rounds #{rounds} outside #{MIN_VISUAL_REVIEW_ROUNDS}..#{MAX_VISUAL_REVIEW_ROUNDS}; clamping")
    end
    clamped
  rescue ArgumentError, TypeError
    raise ParseError, "visual_review.rounds: must be an integer"
  end

  def parse_project(raw)
    return nil if raw.nil?
    raise ParseError, "project: must be a mapping" unless raw.is_a?(Hash)

    id = raw["id"].to_s.strip.presence
    raise ParseError, "project.id: must match #{PROJECT_ID_PATTERN.inspect}" if id && !id.match?(PROJECT_ID_PATTERN)

    path = raw["path"].to_s.strip
    if path.start_with?("/") || path.end_with?("/")
      raise ParseError, "project.path: must not start or end with /"
    end

    ProjectConfig.new(
      id: id,
      label: raw["label"].to_s.strip.presence,
      kind: raw["kind"].to_s.strip.presence,
      path: path.presence,
      capabilities: parse_capabilities(raw["capabilities"], "project.capabilities")
    )
  end

  def parse_hooks(raw)
    return nil if raw.nil?
    raise ParseError, "hooks: must be a mapping" unless raw.is_a?(Hash)

    post_checkout = raw["post_checkout"]
    unless post_checkout.nil? || post_checkout.is_a?(Array)
      raise ParseError, "hooks.post_checkout: must be an array of commands"
    end

    HooksConfig.new(
      post_checkout: Array(post_checkout).map(&:to_s).map(&:strip).reject(&:empty?)
    )
  end

  # Re-running a grader that already passed, on inputs that did not change,
  # is never useful. It costs a full grader execution to re-derive a result
  # already on record, and it makes the loop's failing-set comparison noisier
  # -- which matters, because that comparison is what decides whether a loop
  # is making progress or should be abandoned.
  #
  # This defaulted to false, so the carry-forward path below was dead for any
  # repository that had not opted in. Measured over 24 hours of production:
  # 151 already-passing graders re-ran on iteration 2 against 47 that had
  # genuinely failed, i.e. three quarters of second-iteration grader work
  # re-confirmed what was already known.
  #
  # Carrying forward is safe because it is gated on TargetHealthReuse, which
  # recomputes the target's input/command/environment fingerprints from the
  # current workspace and requires both a matching passing health record and
  # healthy dependencies. A grader whose inputs changed cannot match, so it
  # re-runs. A repository that wants the old behavior sets
  # `grade.rerun_only_failed: false` explicitly.
  DEFAULT_RERUN_ONLY_FAILED = true

  def parse_grade(raw)
    return nil if raw.nil?

    case raw
    when Array
      GradeConfig.new(
        max_iterations: AppSetting.grade_max_iterations,
        failures: DEFAULT_GRADE_FAILURE_POLICY,
        steps: parse_grade_steps(raw),
        rerun_only_failed: DEFAULT_RERUN_ONLY_FAILED
      )
    when Hash
      failures = parse_grade_failure_policy(raw.fetch("failures", DEFAULT_GRADE_FAILURE_POLICY), "grade.failures")
      GradeConfig.new(
        max_iterations: parse_max_iterations(raw.fetch("max_iterations", AppSetting.grade_max_iterations)),
        failures: failures,
        steps: parse_grade_steps(raw["steps"], default_failures: failures),
        rerun_only_failed: parse_rerun_only_failed(raw.fetch("rerun_only_failed", DEFAULT_RERUN_ONLY_FAILED))
      )
    else
      raise ParseError, "grade: must be a mapping or an array of steps"
    end
  end

  def parse_grade_steps(raw, default_failures: DEFAULT_GRADE_FAILURE_POLICY)
    raise ParseError, "grade.steps: must be an array" unless raw.is_a?(Array)

    seen = Set.new
    raw.each_with_index.flat_map do |step, index|
      parse_grade_step_entry(step, index, seen, default_failures: default_failures)
    end
  end

  def parse_grade_step_entry(raw, index, seen, default_failures:)
    label = "grade.steps[#{index}]"
    raise ParseError, "#{label}: must be a mapping" unless raw.is_a?(Hash)

    type = raw["type"].to_s.strip.presence
    if type.blank? || type == "custom"
      return [ parse_grade_step(raw, index, seen, default_failures: default_failures) ]
    end

    raise ParseError, "#{label}.run: cannot be used with plugin grader type #{type.inspect}; use type: custom for shell commands" if raw["run"].present?

    steps = expand_plugin_grade_type(type, raw, label, default_failures: default_failures)
    raise ParseError, "#{label}: plugin grader type #{type.inspect} produced no grade steps" if steps.empty?

    steps = steps.map do |step|
      next step unless raw.key?("technically_overridable")

      step.with(metadata: step.metadata.merge(
        "technically_overridable" => parse_technically_overridable(raw["technically_overridable"], label)
      ))
    end
    steps.each_with_index do |step, expanded_index|
      raise ParseError, "#{label}: plugin grader type #{type.inspect} produced an invalid grade step" unless step.is_a?(GradeStep)
      validate_grade_step!(step, "#{label}.expanded[#{expanded_index}]", seen)
    end
    with_fail_fast(steps, raw, label)
  end

  def parse_grade_step(raw, index, seen, default_failures:)
    label = "grade.steps[#{index}]"
    raise ParseError, "#{label}: must be a mapping" unless raw.is_a?(Hash)

    name = raw["name"].to_s.strip
    raise ParseError, "#{label}.name: is required" if name.empty?
    raise ParseError, "#{label}.name: must match #{GRADE_NAME_PATTERN.inspect}" unless name.match?(GRADE_NAME_PATTERN)
    remember_unique_name!(seen, name, label)

    run = raw["run"].to_s.strip
    raise ParseError, "#{label}.run: is required" if run.empty?
    ci = raw["ci"].to_s.strip.presence
    phases = parse_grade_phases(raw["phases"], "#{label}.phases")

    when_files_changed = raw["when_files_changed"]
    if !when_files_changed.nil?
      raise ParseError, "#{label}.when_files_changed: must be an array" unless when_files_changed.is_a?(Array)
      when_files_changed = when_files_changed.map { |p| p.to_s.strip }.reject(&:empty?)
    end

    failures = parse_grade_failure_policy(raw.fetch("failures", default_failures), "grade step #{name.inspect} failures")

    step = GradeStep.new(
      name: name,
      display_name: raw["display_name"].to_s.strip.presence,
      run: run,
      ci: ci,
      phases: phases,
      description: raw["description"].to_s.strip.presence,
      required: raw["required"].nil? ? true : ActiveModel::Type::Boolean.new.cast(raw["required"]),
      timeout_minutes: parse_timeout_minutes(raw.fetch("timeout_minutes", DEFAULT_GRADE_TIMEOUT_MINUTES), name),
      when_files_changed: when_files_changed,
      junit_output: raw["junit_output"]&.to_s&.strip&.presence,
      failures: failures,
      base_retry: parse_base_retry(raw["base_retry"], "#{label}.base_retry") || default_base_retry_for_custom_grader(raw, failures),
      deps: parse_dependency_refs(raw["deps"] || raw["dependencies"], "#{label}.deps"),
      metadata: grade_metadata_with_override(raw, label),
      capabilities: parse_capabilities(raw["capabilities"], "#{label}.capabilities"),
      resources: parse_grade_resources(raw["resources"], "#{label}.resources")
    )
    with_fail_fast([ step ], raw, label).first
  end

  # `fail_fast:` marks a grader whose genuine test failure ends its grading
  # round at once: the round's other unfinished graders are stopped instead of
  # awaited (GraderFailFast). `true` applies in every phase the grader runs
  # in; a list names the phases. Each grade step records the phases it fails
  # fast in, so a typed grader that expands into a step per phase marks only
  # the steps that run in a named phase.
  def with_fail_fast(steps, raw, label)
    return steps unless raw.key?("fail_fast")

    requested = parse_fail_fast(raw["fail_fast"], "#{label}.fail_fast")
    return steps if requested == false

    grader_phases = steps.flat_map(&:phases).uniq
    if requested.is_a?(Array) && (unknown = requested - grader_phases).any?
      raise ParseError, "#{label}.fail_fast: names #{unknown.join(', ')}, which this grader does not run in (it runs in #{grader_phases.join(', ')})"
    end

    steps.map do |step|
      phases = requested == true ? step.phases : requested & step.phases
      next step if phases.empty?

      step.with(metadata: step.metadata.merge(GraderFailFast::PHASES_KEY => phases))
    end
  end

  def parse_fail_fast(value, label)
    return value if value == true || value == false

    phases = (value.is_a?(String) ? [ value ] : value)
    unless phases.is_a?(Array) && phases.any? && phases.all? { |phase| phase.is_a?(String) && phase.strip.present? }
      raise ParseError, "#{label}: must be true, false, or a phase or list of phases"
    end

    phases.map(&:strip).uniq
  end

  def parse_grade_resources(raw, label)
    GraderResourceRequest.parse(raw)
  rescue ArgumentError => e
    raise ParseError, "#{label}: #{e.message}"
  end

  def expand_plugin_grade_type(type, raw, label, default_failures:)
    provider_config = raw.deep_stringify_keys
    provider_config["_syrus_project_path"] = @project_path if @project_path
    context = Syrus::Plugin::Context::GraderContext.new(
      config: provider_config, default_failures:, workspace_path: @workspace_root&.to_s, project_path: @project_path
    )
    Array(Syrus::Plugin::Dispatch.call(:ecosystem, :grader_types, context, key: type))
  rescue Syrus::Plugin::Dispatch::MissingKey
    raise ParseError, "#{label}.type: unknown grader type #{type.inspect}"
  rescue Syrus::Plugin::Dispatch::ValidationError => e
    raise ParseError, "#{label}.type #{type.inspect}: #{e.message}"
  end

  def validate_grade_step!(step, label, seen)
    name = step.name.to_s.strip
    run = step.run.to_s.strip
    raise ParseError, "#{label}.name: is required" if name.empty?
    raise ParseError, "#{label}.name: must match #{GRADE_NAME_PATTERN.inspect}" unless name.match?(GRADE_NAME_PATTERN)
    raise ParseError, "#{label}.run: is required" if run.empty?
    remember_unique_name!(seen, name, label)
  end

  def parse_grade_metadata(raw, label)
    return {} unless raw.key?("metadata")
    raise ParseError, "#{label}.metadata: must be a mapping" unless raw["metadata"].is_a?(Hash)

    raw["metadata"].deep_stringify_keys
  end

  def grade_metadata_with_override(raw, label)
    metadata = parse_grade_metadata(raw, label)
    return metadata unless raw.key?("technically_overridable")

    metadata.merge("technically_overridable" => parse_technically_overridable(raw["technically_overridable"], label))
  end

  def parse_technically_overridable(value, label)
    unless value == true || value == false
      raise ParseError, "#{label}.technically_overridable: must be true or false"
    end

    value
  end

  def parse_base_retry(raw, label)
    return nil if raw.nil? || raw == false
    if raw.is_a?(String)
      command = raw.strip.presence
      return command && BaseRetry.new(strategy: "command", command: command)
    end
    raise ParseError, "#{label}: must be a string or mapping" unless raw.is_a?(Hash)

    command = raw["command"]&.to_s&.strip&.presence
    strategy = raw["strategy"]&.to_s&.strip&.presence
    strategy ||= "command" if command
    strategy ||= "files_as_args" if ActiveModel::Type::Boolean.new.cast(raw["files_as_args"])
    allowed = %w[command files_as_args plugin full_command]
    raise ParseError, "#{label}.strategy: must be one of #{allowed.join(', ')}" unless allowed.include?(strategy)
    raise ParseError, "#{label}.command: is required for strategy command" if strategy == "command" && command.blank?

    BaseRetry.new(strategy: strategy, command: command)
  end

  # A custom grader (simulator, build, schema check, ...) has no
  # `:test_evidence` provider to compare failed test identities against a
  # base-revision rerun, so without an explicit `base_retry:` it never got
  # any base-revision comparison at all -- `failures: allow_inherited` alone
  # only bought the cached-conclusion/output-fingerprint fallback, which a
  # flaky or nondeterministic command rarely satisfies. Rerunning the
  # grader's own already-configured command at the base revision is safe
  # (it is the exact command the operator already trusted enough to run
  # against the candidate) and requires no extra config, so default to it
  # once the operator has opted into `allow_inherited` at all. An explicit
  # `base_retry:` key (including `false`/blank, to opt out) always wins.
  def default_base_retry_for_custom_grader(raw, failures)
    return nil unless failures == "allow_inherited"
    return nil if raw.key?("base_retry")

    BaseRetry.new(strategy: "full_command", command: nil)
  end

  def parse_targets(raw)
    return [] if raw.nil?
    raise ParseError, "targets: must be an array" unless raw.is_a?(Array)

    seen = Set.new
    raw.each_with_index.map do |item, index|
      label = "targets[#{index}]"
      raise ParseError, "#{label}: must be a mapping" unless item.is_a?(Hash)

      name = item["name"].to_s.strip
      raise ParseError, "#{label}.name: is required" if name.empty?
      remember_unique_name!(seen, name, label)

      kind = item["kind"].to_s.strip.presence || "library"
      unless TARGET_KINDS.include?(kind)
        raise ParseError, "#{label}.kind: must be one of #{TARGET_KINDS.join(', ')}"
      end

      TargetConfig.new(
        name: name,
        kind: kind,
        command: (item["run"] || item["command"]).to_s.strip.presence,
        sources: parse_target_sources(item["sources"] || item["source_scope"], "#{label}.sources"),
        deps: parse_dependency_refs(item["deps"] || item["dependencies"], "#{label}.deps"),
        phases: parse_target_phases(item["phases"], "#{label}.phases"),
        required: item.key?("required") ? ActiveModel::Type::Boolean.new.cast(item["required"]) : false,
        timeout_minutes: parse_target_timeout_minutes(item["timeout_minutes"], label),
        metadata: parse_target_metadata(item, label),
        capabilities: parse_capabilities(item["capabilities"], "#{label}.capabilities")
      )
    end
  end

  def parse_scripts(raw)
    return {} if raw.nil?
    raise ParseError, "scripts: must be a mapping" unless raw.is_a?(Hash)

    seen = Set.new
    raw.each_with_object({}) do |(name, item), scripts|
      key = name.to_s.strip
      label = "scripts.#{key.presence || '<blank>'}"
      raise ParseError, "#{label}: name must not be blank" if key.empty?
      raise ParseError, "#{label}: name must match #{GRADE_NAME_PATTERN.inspect}" unless key.match?(GRADE_NAME_PATTERN)
      remember_unique_name!(seen, key, label)
      raise ParseError, "#{label}: must be a mapping" unless item.is_a?(Hash)

      command = item["run"].to_s.strip.presence || item["command"].to_s.strip.presence
      raise ParseError, "#{label}.run: is required" if command.blank?

      scripts[key] = ScriptConfig.new(
        name: key,
        command: command,
        description: item["description"].to_s.strip.presence,
        credentials: parse_script_credentials(item["credentials"], "#{label}.credentials"),
        allow_agent_invocation: item.key?("allow_agent_invocation") ? ActiveModel::Type::Boolean.new.cast(item["allow_agent_invocation"]) : false
      )
    end
  end

  def parse_script_credentials(raw, label)
    return [] if raw.nil?
    raise ParseError, "#{label}: must be an array" unless raw.is_a?(Array)

    raw.each_with_index.map do |item, index|
      item_label = "#{label}[#{index}]"
      raise ParseError, "#{item_label}: must be a mapping" unless item.is_a?(Hash)

      name = item["name"].to_s.strip.presence || "credential"
      raise ParseError, "#{item_label}.name: must match #{GRADE_NAME_PATTERN.inspect}" unless name.match?(GRADE_NAME_PATTERN)

      credential = item["credential"].to_s.strip
      raise ParseError, "#{item_label}.credential: is required" if credential.empty?
      if credential.include?("\n") || credential.match?(SCRIPT_CREDENTIAL_HANDLE_SECRET_PATTERN)
        raise ParseError, "#{item_label}.credential: must be a credential handle, not secret material"
      end

      type = item["type"].to_s.strip.downcase
      raise ParseError, "#{item_label}.type: is required" if type.empty?
      raise ParseError, "#{item_label}.type: must match #{CREDENTIAL_TYPE_NAME_PATTERN.inspect}" unless type.match?(CREDENTIAL_TYPE_NAME_PATTERN)

      wrapper = item["wrapper"].to_s.strip.presence || "exec"
      unless %w[exec ssh-agent].include?(wrapper)
        raise ParseError, "#{item_label}.wrapper: must be one of exec, ssh-agent"
      end

      env = item["env"].to_s.strip.presence
      raise ParseError, "#{item_label}.env: is only valid with wrapper exec" if env && wrapper != "exec"

      ScriptCredentialRequirement.new(
        name: name,
        credential: credential,
        type: type,
        wrapper: wrapper,
        env: env,
        purpose: item["purpose"].to_s.strip.presence,
        tool: item["tool"].to_s.strip.presence,
        target: parse_script_credential_target(item["target"], "#{item_label}.target")
      )
    end
  end

  def parse_script_credential_target(raw, label)
    return {} if raw.nil?
    raise ParseError, "#{label}: must be a mapping" unless raw.is_a?(Hash)

    raw.deep_stringify_keys.each_with_object({}) do |(key, value), target|
      name = key.to_s.strip
      raise ParseError, "#{label}: contains a blank key" if name.empty?
      if name.match?(SECRET_KEY_PATTERN)
        raise ParseError, "#{label}: must not include secret-bearing keys"
      end
      string_value = value.to_s
      if value.is_a?(Hash) || value.is_a?(Array) || string_value.include?("\n") || string_value.match?(SCRIPT_CREDENTIAL_HANDLE_SECRET_PATTERN)
        raise ParseError, "#{label}.#{name}: must contain only safe display values"
      end

      target[name] = string_value
    end
  end

  def parse_capabilities(raw, label)
    return nil if raw.nil?
    raise ParseError, "#{label}: must be a mapping" unless raw.is_a?(Hash)

    raw = raw.deep_stringify_keys
    PlannedExecutionRequirement.validate_capability_keys!(raw)

    capabilities = TargetGraph::ExecutionCapabilities.new(
      os: parse_capability_values(raw["os"], "#{label}.os"),
      arch: [],
      toolchain: [],
      runtime: []
    )
    capabilities.empty? ? nil : capabilities
  rescue ArgumentError => e
    raise ParseError, "#{label}.#{e.message}"
  end

  def parse_capability_values(raw, label)
    case raw
    when nil then []
    when String, Symbol then [ raw ]
    when Array then raw
    else raise ParseError, "#{label}: must be a string or an array of strings"
    end
  end

  def parse_target_graph(raw)
    return TargetGraphConfig.new(imports: []) if raw.nil?
    raise ParseError, "target_graph: must be a mapping" unless raw.is_a?(Hash)

    TargetGraphConfig.new(imports: parse_target_graph_imports(raw["imports"]))
  end

  def parse_target_graph_imports(raw)
    return [] if raw.nil?
    raise ParseError, "target_graph.imports: must be an array" unless raw.is_a?(Array)

    raw.each_with_index.map do |item, index|
      label = "target_graph.imports[#{index}]"
      raise ParseError, "#{label}: must be a mapping" unless item.is_a?(Hash)

      provider = item["provider"].to_s.strip
      raise ParseError, "#{label}.provider: is required" if provider.empty?
      unless provider.match?(PROJECT_ID_PATTERN)
        raise ParseError, "#{label}.provider: must match #{PROJECT_ID_PATTERN.inspect}"
      end

      failures = item.fetch("failures", "strict").to_s.strip.presence || "strict"
      unless TARGET_GRAPH_IMPORT_FAILURE_POLICIES.include?(failures)
        raise ParseError, "#{label}.failures: must be one of #{TARGET_GRAPH_IMPORT_FAILURE_POLICIES.join(', ')}"
      end

      config =
        if item.key?("config")
          item["config"]
        elsif item.key?("options")
          item["options"]
        else
          {}
        end
      raise ParseError, "#{label}.config: must be a mapping" unless config.is_a?(Hash)

      TargetGraphImportConfig.new(provider: provider, failures: failures, config: config.deep_stringify_keys)
    end
  end

  def parse_target_sources(raw, label)
    sources = parse_globs(raw, label, required: false)
    invalid = sources.select { |source| invalid_target_source_scope?(source) }
    if invalid.any?
      raise ParseError, "#{label}: must be relative paths inside the declaring .syrus.yml directory; invalid #{invalid.join(', ')}"
    end

    sources
  end

  def invalid_target_source_scope?(source)
    source.start_with?("/") || source.split("/").include?("..")
  end

  def parse_target_phases(raw, label)
    return [] if raw.nil?

    parse_grade_phases(raw, label)
  end

  def parse_target_timeout_minutes(raw, label)
    return nil if raw.nil?

    minutes = Integer(raw)
    raise ParseError, "#{label}.timeout_minutes: must be a positive integer" unless minutes.positive?

    minutes
  rescue ArgumentError, TypeError
    raise ParseError, "#{label}.timeout_minutes: must be a positive integer"
  end

  def parse_target_metadata(item, label)
    metadata = {}
    %w[
      cost
      critical
      downstream_dependents
      recent_failures
      release_relevance
      hot
      opportunistic_build
      main_build
      ci_checks
      ci_check_names
      github_checks
    ].each do |key|
      metadata[key] = item[key] if item.key?(key)
    end

    if item.key?("artifacts")
      metadata["artifacts"] = parse_globs(item["artifacts"], "#{label}.artifacts", required: false)
    end

    metadata
  end

  def parse_dependency_refs(raw, label)
    refs =
      case raw
      when nil then []
      when String then [ raw ]
      when Array then raw
      else raise ParseError, "#{label}: must be a label string or an array of label strings"
      end

    refs = refs.map { |ref| ref.to_s.strip }.reject(&:empty?)
    refs.each do |ref|
      unless ref.start_with?("//") || ref.start_with?(":")
        raise ParseError, "#{label}: #{ref.inspect} must start with // or :"
      end
    end
    refs
  end

  def parse_grade_failure_policy(raw, label)
    value = raw.to_s.strip.presence
    return DEFAULT_GRADE_FAILURE_POLICY if value.blank?
    return value if value.in?(GRADE_FAILURE_POLICIES)

    raise ParseError, "#{label}: must be one of #{GRADE_FAILURE_POLICIES.join(', ')}"
  end

  def parse_grade_phases(raw, label)
    phases =
      case raw
      when nil then DEFAULT_GRADE_PHASES
      when String then [ raw ]
      when Array then raw
      else raise ParseError, "#{label}: must be a phase string or an array of phase strings"
      end

    phases = phases.map { |phase| phase.to_s.strip }.reject(&:empty?).uniq
    raise ParseError, "#{label}: must not be empty" if phases.empty?

    phases
  end

  def validate_delivery_grade_phases!(raw_delivery, delivery, grade)
    return if raw_delivery.nil? || delivery.tracks.nil?

    declared_phases = Array(grade&.steps).flat_map(&:phases).to_set
    raw_delivery.fetch("tracks", {}).each do |track_name, raw_track|
      raw_grade_phases = raw_track.fetch("grade_phases", {})
      track = delivery.tracks.fetch(track_name.to_s)
      {
        "review" => track.review_grade_phase,
        "landing" => track.landing_grade_phase,
        "branch_health" => track.branch_health_grade_phase
      }.each do |kind, phase|
        next unless raw_grade_phases.key?(kind)
        next if declared_phases.include?(phase)

        raise ParseError,
              "delivery.tracks.#{track.name}.grade_phases.#{kind}: #{phase.inspect} is not declared by any grade.steps[].phases"
      end
    end
  end

  def parse_timeout_minutes(raw, name)
    minutes = Integer(raw)
    raise ParseError, "grade step #{name.inspect} timeout_minutes: must be a positive integer" unless minutes.positive?

    if minutes > MAX_GRADE_TIMEOUT_MINUTES
      Rails.logger.warn("[SyrusYml] grade step #{name.inspect} timeout_minutes #{minutes} exceeds #{MAX_GRADE_TIMEOUT_MINUTES}; clamping")
      MAX_GRADE_TIMEOUT_MINUTES
    else
      minutes
    end
  rescue ArgumentError, TypeError, FloatDomainError
    raise ParseError, "grade step #{name.inspect} timeout_minutes: must be an integer"
  end

  def parse_max_iterations(raw)
    iterations = Integer(raw)
    clamped = iterations.clamp(MIN_GRADE_MAX_ITERATIONS, MAX_GRADE_MAX_ITERATIONS)
    if clamped != iterations
      Rails.logger.warn("[SyrusYml] grade.max_iterations #{iterations} outside #{MIN_GRADE_MAX_ITERATIONS}..#{MAX_GRADE_MAX_ITERATIONS}; clamping")
    end
    clamped
  rescue ArgumentError, TypeError
    raise ParseError, "grade.max_iterations: must be an integer"
  end

  def parse_rerun_only_failed(raw)
    raise ParseError, "grade.rerun_only_failed: must be a boolean" unless [ true, false ].include?(raw)

    raw
  end

  def parse_adversarial_review_criteria(raw)
    parse_string_array(raw, "adversarial_review.criteria")
  end

  def parse_string_array(raw, label)
    return [] if raw.nil?
    raise ParseError, "#{label}: must be an array of strings" unless raw.is_a?(Array)

    raw.each_with_index.map do |item, index|
      raise ParseError, "#{label}[#{index}]: must be a string" unless item.is_a?(String)

      item.strip
    end.reject(&:empty?)
  end

  def parse_preview(raw)
    return nil if raw.nil?
    raise ParseError, "preview: must be a mapping" unless raw.is_a?(Hash)

    start = raw["start"].to_s.strip
    raise ParseError, "preview.start: is required" if start.empty?

    PreviewConfig.new(
      start:        start,
      setup:        parse_preview_commands(raw["setup"], "preview.setup"),
      seed:         raw["seed"].to_s.strip.presence,
      health_check: raw["health_check"].to_s.strip.presence || "/",
      health_check_timeout_seconds: parse_preview_health_check_timeout(raw["health_check_timeout_seconds"]),
      logs:         Array(raw["logs"]).map { |p| p.to_s.strip }.reject(&:empty?),
      env:          parse_preview_env(raw["env"]),
      unset_env:    parse_preview_unset_env(raw["unset_env"])
    )
  end

  def parse_preview_health_check_timeout(raw)
    return nil if raw.nil?

    value = Integer(raw, exception: false)
    raise ParseError, "preview.health_check_timeout_seconds: must be a positive integer" unless value&.positive?

    value
  end

  def parse_preview_env(raw)
    return {} if raw.nil?
    raise ParseError, "preview.env: must be a mapping" unless raw.is_a?(Hash)

    raw.each_with_object({}) do |(key, value), env|
      name = key.to_s.strip
      raise ParseError, "preview.env: contains a blank key" if name.empty?
      env[name] = value.to_s
    end
  end

  def parse_preview_commands(raw, label)
    case raw
    when nil then []
    when String then [ raw.to_s.strip ].reject(&:empty?)
    when Array then raw.map { |command| command.to_s.strip }.reject(&:empty?)
    else raise ParseError, "#{label}: must be a string or an array of commands"
    end
  end

  def parse_preview_unset_env(raw)
    return [] if raw.nil?
    values =
      case raw
      when String then [ raw ]
      when Array then raw
      else raise ParseError, "preview.unset_env: must be a string or an array of strings"
      end

    values.map { |name| name.to_s.strip }.reject(&:empty?)
  end

  def parse_adversarial_review_rounds(raw)
    rounds = Integer(raw)
    clamped = rounds.clamp(MIN_ADVERSARIAL_REVIEW_ROUNDS, MAX_ADVERSARIAL_REVIEW_ROUNDS)
    if clamped != rounds
      Rails.logger.warn("[SyrusYml] adversarial_review.rounds #{rounds} outside #{MIN_ADVERSARIAL_REVIEW_ROUNDS}..#{MAX_ADVERSARIAL_REVIEW_ROUNDS}; clamping")
    end
    clamped
  rescue ArgumentError, TypeError
    raise ParseError, "adversarial_review.rounds: must be an integer"
  end

  def parse_deployment_stages(raw)
    return [] if raw.nil?
    raise ParseError, "deployment_stages: must be an array" unless raw.is_a?(Array)

    seen = Set.new
    raw.each_with_index.map do |item, index|
      parse_deployment_stage(item, index, seen)
    end
  end

  def parse_deployment_stage(raw, index, seen)
    label = "deployment_stages[#{index}]"
    raise ParseError, "#{label}: must be a mapping" unless raw.is_a?(Hash)

    name = raw["name"].to_s.strip
    raise ParseError, "#{label}.name: is required" if name.empty?
    unless name.match?(DEPLOYMENT_STAGE_NAME_PATTERN)
      raise ParseError, "#{label}.name: must contain only alphanumeric characters and underscores"
    end
    remember_unique_name!(seen, name, label)

    tag = raw["tag"].to_s.strip.presence
    tag_pattern = raw["tag_pattern"].to_s.strip.presence
    scope = raw.key?("scope") ? raw["scope"].to_s.strip : DEFAULT_DEPLOYMENT_STAGE_SCOPE
    unless DEPLOYMENT_STAGE_SCOPES.include?(scope)
      raise ParseError, "#{label}.scope: must be repository (project-scoped deployment stages are not supported yet)"
    end
    if raw.key?("project_id")
      raise ParseError, "#{label}.project_id: is reserved for future project-scoped deployment stages"
    end

    if tag.nil? && tag_pattern.nil?
      raise ParseError, "#{label}: must specify either 'tag' or 'tag_pattern'"
    end
    if tag && tag_pattern
      raise ParseError, "#{label}: cannot specify both 'tag' and 'tag_pattern'"
    end

    display_label = raw["label"].to_s.strip.presence || name.tr("_", " ").split.map(&:capitalize).join(" ")

    DeploymentStage.new(name: name, label: display_label, tag: tag, tag_pattern: tag_pattern)
  end

  # Independent trigger mechanism from `deployment_stages` above: this
  # configures Syrus to actually *run* a deploy command (manual button or
  # continuous auto-trigger), not to track a read-only tag against an
  # external pipeline. Omitting `deploy:` disables the feature for the
  # repository — same safe-default posture as `formatters:`/`generated:`.
  def parse_deploy(raw)
    return nil if raw.nil?
    raise ParseError, "deploy: must be a mapping" unless raw.is_a?(Hash)

    type = raw["type"]&.to_s&.strip.presence
    plan = expand_deploy_type(type, raw) if type
    run = plan ? plan.script : raw["run"].to_s.strip
    raise ParseError, "deploy.run: is required" if run.empty?
    raise ParseError, "deploy.run: cannot be combined with deploy.type" if plan && raw["run"].present?

    mode = raw.key?("mode") ? raw["mode"].to_s.strip : DEFAULT_DEPLOY_MODE
    raise ParseError, "deploy.mode: must be one of #{DEPLOY_MODES.join(', ')}" unless DEPLOY_MODES.include?(mode)

    DeployConfig.new(
      mode: mode,
      run: run,
      allow_unapproved: ActiveModel::Type::Boolean.new.cast(raw["allow_unapproved"]) || false,
      min_interval_minutes: parse_deploy_min_interval_minutes(raw["min_interval_minutes"]),
      timeout_minutes: parse_deploy_timeout_minutes(raw["timeout_minutes"]),
      capabilities: parse_capabilities(raw["capabilities"], "deploy.capabilities"),
      type: type,
      plan: plan,
      credentials: parse_deploy_credentials(raw["credentials"]),
      triggers: parse_deploy_triggers(raw["trigger"])
    )
  end

  def parse_deploy_triggers(raw)
    return DEFAULT_DEPLOY_TRIGGERS if raw.nil?

    values = Array(raw).map { |value| value.to_s.strip }
    unknown = values - DEPLOY_TRIGGERS
    if values.empty? || unknown.any?
      raise ParseError, "deploy.trigger: must be one or more of #{DEPLOY_TRIGGERS.join(', ')}"
    end

    values.uniq
  end

  # Typed deploys mirror typed graders: the `ecosystem` family's
  # `deploy_types` capability, keyed by `type`, returns a DeployPlan. A
  # provider that rejects the configuration raises ArgumentError, reported
  # as a parse error naming the type.
  def expand_deploy_type(type, raw)
    context = Syrus::Plugin::Context::DeployContext.new(
      config: raw.deep_stringify_keys, workspace_path: @workspace_root&.to_s, project_path: @project_path
    )
    Syrus::Plugin::Dispatch.call(:ecosystem, :deploy_types, context, key: type)
  rescue Syrus::Plugin::Dispatch::MissingKey
    raise ParseError, "deploy.type: unknown deploy type #{type.inspect}"
  rescue Syrus::Plugin::Dispatch::ValidationError, ArgumentError => e
    raise ParseError, "deploy.type #{type.inspect}: #{e.message}"
  end

  def parse_deploy_timeout_minutes(raw)
    return DEFAULT_DEPLOY_TIMEOUT_MINUTES if raw.nil?
    raise ParseError, "deploy.timeout_minutes: must be a positive integer" if raw.is_a?(Float)

    minutes = Integer(raw)
    raise ParseError, "deploy.timeout_minutes: must be a positive integer" unless minutes.positive?

    minutes
  rescue ArgumentError, TypeError
    raise ParseError, "deploy.timeout_minutes: must be a positive integer"
  end

  def parse_deploy_credentials(raw)
    return [] if raw.nil?
    raise ParseError, "deploy.credentials: must be an array" unless raw.is_a?(Array)

    seen_env = Set.new
    raw.each_with_index.map do |item, index|
      label = "deploy.credentials[#{index}]"
      raise ParseError, "#{label}: must be a mapping" unless item.is_a?(Hash)
      raise ParseError, "#{label}.wrapper: is not supported" if item.key?("wrapper")

      shared = begin
        parse_script_credentials([ item.except("env", "file_env") ], "deploy.credentials").first
      rescue ParseError => e
        raise ParseError, e.message.sub("deploy.credentials[0]", label)
      end
      if item["tool"].present?
        raise ParseError, "#{label}.tool: not supported; deploy credentials always lease as the raw credential.exec consumer"
      end
      env = item["env"].to_s.strip.presence
      file_env = item["file_env"].to_s.strip.presence
      raise ParseError, "#{label}: exactly one of env or file_env is required" if env.nil? == file_env.nil?

      target_name = env || file_env
      unless target_name.match?(DEPLOY_ENV_NAME_PATTERN)
        raise ParseError, "#{label}.#{env ? 'env' : 'file_env'}: must be an ENV variable name like DEPLOY_TOKEN"
      end
      raise ParseError, "#{label}: duplicate ENV variable #{target_name}" unless seen_env.add?(target_name)

      DeployCredentialRequirement.new(
        name: shared.name, credential: shared.credential, type: shared.type,
        env: env, file_env: file_env, purpose: shared.purpose, tool: nil, target: shared.target
      )
    end
  end

  def parse_deploy_min_interval_minutes(raw)
    return nil if raw.nil?

    minutes = Integer(raw)
    raise ParseError, "deploy.min_interval_minutes: must be a positive integer" unless minutes.positive?

    minutes
  rescue ArgumentError, TypeError
    raise ParseError, "deploy.min_interval_minutes: must be a positive integer"
  end

  def parse_delivery(raw)
    return nil if raw.nil?
    raise ParseError, "delivery: must be a mapping" unless raw.is_a?(Hash)

    DeliveryConfig.new(
      tracks: raw.key?("tracks") ? parse_delivery_tracks(raw["tracks"]) : nil,
      promotion: parse_delivery_promotion(raw["promotion"]),
      hotfix_sync: parse_delivery_hotfix_sync(raw["hotfix_sync"]),
      upstream_export: parse_delivery_upstream_export(raw["upstream_export"]),
      ref_movement_actions: raw.key?("ref_movement_actions") ? parse_delivery_ref_movement_actions(raw["ref_movement_actions"]) : nil
    )
  end

  # Fills in the plan's "Backward Compatibility And Defaults" shape so
  # `Config#delivery` is always usable without a nil check, whether
  # `delivery:` was absent entirely or present but missing some sub-blocks.
  def normalize_delivery(raw_delivery)
    DeliveryConfig.new(
      tracks: raw_delivery&.tracks || default_delivery_tracks,
      promotion: raw_delivery&.promotion || default_delivery_promotion,
      hotfix_sync: raw_delivery&.hotfix_sync || default_delivery_hotfix_sync,
      upstream_export: raw_delivery&.upstream_export || default_delivery_upstream_export,
      ref_movement_actions: raw_delivery&.ref_movement_actions || {}
    )
  end

  def default_delivery_tracks
    {
      DEFAULT_DELIVERY_TRACK_NAME => DeliveryTrack.new(
        name: DEFAULT_DELIVERY_TRACK_NAME,
        branch: nil,
        review_grade_phase: DEFAULT_DELIVERY_REVIEW_PHASE,
        landing_grade_phase: DEFAULT_DELIVERY_LANDING_PHASE,
        ci_failure_grade_phase: DEFAULT_DELIVERY_CI_FAILURE_PHASE,
        branch_health_grade_phase: DEFAULT_DELIVERY_BRANCH_HEALTH_PHASE,
        after_landing_sync_to: nil
      )
    }
  end

  def default_delivery_promotion
    DeliveryPromotionConfig.new(enabled: false, mode: DEFAULT_DELIVERY_PROMOTION_MODE, approval_required: false, grade_phases: [], repair_skill: nil)
  end

  def default_delivery_hotfix_sync
    DeliveryHotfixSyncConfig.new(enabled: false, direction: DEFAULT_DELIVERY_HOTFIX_SYNC_DIRECTION, mode: DEFAULT_DELIVERY_HOTFIX_SYNC_MODE, grade_phases: [], repair_skill: nil)
  end

  def default_delivery_upstream_export
    DeliveryUpstreamExportConfig.new(enabled: false, mode: DEFAULT_DELIVERY_UPSTREAM_EXPORT_MODE, after_local_approval: true, target: nil)
  end

  def parse_delivery_tracks(raw)
    raise ParseError, "delivery.tracks: must be a mapping" unless raw.is_a?(Hash)
    unless raw.key?(DEFAULT_DELIVERY_TRACK_NAME)
      raise ParseError, "delivery.tracks: must include a #{DEFAULT_DELIVERY_TRACK_NAME.inspect} track"
    end

    raw.each_with_object({}) do |(name, track_raw), tracks|
      label = "delivery.tracks.#{name}"
      key = name.to_s.strip
      raise ParseError, "#{label}: name must not be blank" if key.empty?
      raise ParseError, "#{label}: name must match #{DELIVERY_NAME_PATTERN.inspect}" unless key.match?(DELIVERY_NAME_PATTERN)

      tracks[key] = parse_delivery_track(key, track_raw, label)
    end
  end

  def parse_delivery_track(name, raw, label)
    raise ParseError, "#{label}: must be a mapping" unless raw.is_a?(Hash)

    grade_phases = raw["grade_phases"]
    raise ParseError, "#{label}.grade_phases: must be a mapping" unless grade_phases.nil? || grade_phases.is_a?(Hash)
    grade_phases ||= {}

    after_landing = raw["after_landing"]
    raise ParseError, "#{label}.after_landing: must be a mapping" unless after_landing.nil? || after_landing.is_a?(Hash)

    DeliveryTrack.new(
      name: name,
      branch: raw["branch"].to_s.strip.presence,
      review_grade_phase: grade_phases["review"].to_s.strip.presence || DEFAULT_DELIVERY_REVIEW_PHASE,
      landing_grade_phase: grade_phases["landing"].to_s.strip.presence || DEFAULT_DELIVERY_LANDING_PHASE,
      ci_failure_grade_phase: grade_phases["ci_failure"].to_s.strip.presence || DEFAULT_DELIVERY_CI_FAILURE_PHASE,
      branch_health_grade_phase: grade_phases["branch_health"].to_s.strip.presence || DEFAULT_DELIVERY_BRANCH_HEALTH_PHASE,
      after_landing_sync_to: after_landing && after_landing["sync_to"].to_s.strip.presence
    )
  end

  def parse_delivery_promotion(raw)
    return nil if raw.nil?
    raise ParseError, "delivery.promotion: must be a mapping" unless raw.is_a?(Hash)

    mode = raw.key?("mode") ? raw["mode"].to_s.strip : DEFAULT_DELIVERY_PROMOTION_MODE
    unless DELIVERY_PROMOTION_MODES.include?(mode)
      raise ParseError, "delivery.promotion.mode: must be one of #{DELIVERY_PROMOTION_MODES.join(', ')}"
    end

    DeliveryPromotionConfig.new(
      enabled: ActiveModel::Type::Boolean.new.cast(raw["enabled"]) || false,
      mode: mode,
      approval_required: ActiveModel::Type::Boolean.new.cast(raw["approval_required"]) || false,
      grade_phases: parse_delivery_phase_list(raw["grade_phases"], "delivery.promotion.grade_phases"),
      repair_skill: raw["repair_skill"].to_s.strip.presence
    )
  end

  def parse_delivery_hotfix_sync(raw)
    return nil if raw.nil?
    raise ParseError, "delivery.hotfix_sync: must be a mapping" unless raw.is_a?(Hash)

    direction = raw.key?("direction") ? raw["direction"].to_s.strip : DEFAULT_DELIVERY_HOTFIX_SYNC_DIRECTION
    unless DELIVERY_HOTFIX_SYNC_DIRECTIONS.include?(direction)
      raise ParseError, "delivery.hotfix_sync.direction: must be one of #{DELIVERY_HOTFIX_SYNC_DIRECTIONS.join(', ')}"
    end

    mode = raw.key?("mode") ? raw["mode"].to_s.strip : DEFAULT_DELIVERY_HOTFIX_SYNC_MODE
    unless DELIVERY_HOTFIX_SYNC_MODES.include?(mode)
      raise ParseError, "delivery.hotfix_sync.mode: must be one of #{DELIVERY_HOTFIX_SYNC_MODES.join(', ')}"
    end

    DeliveryHotfixSyncConfig.new(
      enabled: ActiveModel::Type::Boolean.new.cast(raw["enabled"]) || false,
      direction: direction,
      mode: mode,
      grade_phases: parse_delivery_phase_list(raw["grade_phases"], "delivery.hotfix_sync.grade_phases"),
      repair_skill: raw["repair_skill"].to_s.strip.presence
    )
  end

  def parse_delivery_upstream_export(raw)
    return nil if raw.nil?
    raise ParseError, "delivery.upstream_export: must be a mapping" unless raw.is_a?(Hash)

    mode = raw.key?("mode") ? raw["mode"].to_s.strip : DEFAULT_DELIVERY_UPSTREAM_EXPORT_MODE
    unless DELIVERY_UPSTREAM_EXPORT_MODES.include?(mode)
      raise ParseError, "delivery.upstream_export.mode: must be one of #{DELIVERY_UPSTREAM_EXPORT_MODES.join(', ')}"
    end

    DeliveryUpstreamExportConfig.new(
      enabled: ActiveModel::Type::Boolean.new.cast(raw["enabled"]) || false,
      mode: mode,
      after_local_approval: raw.key?("after_local_approval") ? ActiveModel::Type::Boolean.new.cast(raw["after_local_approval"]) : true,
      target: raw["target"].to_s.strip.presence
    )
  end

  def parse_delivery_ref_movement_actions(raw)
    raise ParseError, "delivery.ref_movement_actions: must be a mapping" unless raw.is_a?(Hash)

    raw.each_with_object({}) do |(name, action_raw), actions|
      label = "delivery.ref_movement_actions.#{name}"
      key = name.to_s.strip
      raise ParseError, "#{label}: name must not be blank" if key.empty?
      raise ParseError, "#{label}: name must match #{DELIVERY_NAME_PATTERN.inspect}" unless key.match?(DELIVERY_NAME_PATTERN)

      actions[key] = parse_delivery_ref_movement_action(key, action_raw, label)
    end
  end

  def parse_delivery_ref_movement_action(name, raw, label)
    raise ParseError, "#{label}: must be a mapping" unless raw.is_a?(Hash)

    mode = raw["mode"].to_s.strip
    raise ParseError, "#{label}.mode: is required" if mode.empty?
    raise ParseError, "#{label}.mode: must be one of #{DELIVERY_REF_MOVEMENT_MODES.join(', ')}" unless DELIVERY_REF_MOVEMENT_MODES.include?(mode)

    DeliveryRefMovementAction.new(
      name: name,
      enabled: ActiveModel::Type::Boolean.new.cast(raw["enabled"]) || false,
      source: parse_delivery_ref_endpoint(raw["source"], "#{label}.source"),
      target: parse_delivery_ref_endpoint(raw["target"], "#{label}.target"),
      mode: mode,
      grade_phases: parse_delivery_phase_list(raw["grade_phases"], "#{label}.grade_phases")
    )
  end

  def parse_delivery_ref_endpoint(raw, label)
    raise ParseError, "#{label}: is required" if raw.nil?
    raise ParseError, "#{label}: must be a mapping" unless raw.is_a?(Hash)

    kind = raw["kind"].to_s.strip
    raise ParseError, "#{label}.kind: is required" if kind.empty?

    DeliveryRefEndpoint.new(kind: kind, name: raw["name"].to_s.strip.presence)
  end

  def parse_delivery_phase_list(raw, label)
    phases =
      case raw
      when nil then []
      when String then [ raw ]
      when Array then raw
      else raise ParseError, "#{label}: must be a phase name string or an array of phase name strings"
      end

    phases.map { |phase| phase.to_s.strip }.reject(&:empty?)
  end

  def parse_approval(raw)
    return nil if raw.nil?
    raise ParseError, "approval: must be a mapping" unless raw.is_a?(Hash)

    ApprovalConfig.new(
      job: parse_approval_job(raw["job"]),
      promotion: parse_approval_promotion(raw["promotion"])
    )
  end

  def parse_approval_job(raw)
    return nil if raw.nil?
    raise ParseError, "approval.job: must be a mapping" unless raw.is_a?(Hash)

    required = raw["required"]
    raise ParseError, "approval.job.required: must be a mapping" unless required.nil? || required.is_a?(Hash)
    required ||= {}

    ApprovalJobConfig.new(
      owner_required: required.key?("owner") ? ActiveModel::Type::Boolean.new.cast(required["owner"]) : nil,
      peer_count: required.key?("peer_count") ? parse_non_negative_integer(required["peer_count"], "approval.job.required.peer_count") : nil
    )
  end

  def parse_approval_promotion(raw)
    return nil if raw.nil?
    raise ParseError, "approval.promotion: must be a mapping" unless raw.is_a?(Hash)

    required = raw["required"]
    raise ParseError, "approval.promotion.required: must be a mapping" unless required.nil? || required.is_a?(Hash)
    required ||= {}

    ApprovalPromotionConfig.new(
      maintainer_count: required.key?("maintainer_count") ? parse_non_negative_integer(required["maintainer_count"], "approval.promotion.required.maintainer_count") : nil
    )
  end

  def parse_external_prs(raw)
    return nil if raw.nil?
    raise ParseError, "external_prs: must be a mapping" unless raw.is_a?(Hash)

    ExternalPrsConfig.new(
      ingest: parse_external_prs_ingest(raw["ingest"]),
      bot_prs: parse_external_bot_prs(raw["bot_prs"])
    )
  end

  def parse_external_bot_prs(raw)
    return ExternalBotPrsConfig.default if raw.nil?
    raise ParseError, "external_prs.bot_prs: must be a mapping" unless raw.is_a?(Hash)

    review_feedback = raw.fetch("review_feedback", DEFAULT_EXTERNAL_BOT_PR_REVIEW_FEEDBACK_ACTION).to_s.strip
    unless review_feedback.in?(EXTERNAL_BOT_PR_REVIEW_FEEDBACK_ACTIONS)
      raise ParseError, "external_prs.bot_prs.review_feedback: must be one of #{EXTERNAL_BOT_PR_REVIEW_FEEDBACK_ACTIONS.join(", ")}"
    end
    stale_action = raw.fetch("stale_action", DEFAULT_EXTERNAL_BOT_PR_STALE_ACTION).to_s.strip
    unless stale_action.in?(EXTERNAL_BOT_PR_STALE_ACTIONS)
      raise ParseError, "external_prs.bot_prs.stale_action: must be one of #{EXTERNAL_BOT_PR_STALE_ACTIONS.join(", ")}"
    end

    ExternalBotPrsConfig.new(
      review_feedback: review_feedback,
      stale_action: stale_action,
      max_age_days: raw.key?("max_age_days") ? parse_non_negative_integer(raw["max_age_days"], "external_prs.bot_prs.max_age_days") : DEFAULT_EXTERNAL_BOT_PR_MAX_AGE_DAYS,
      max_commits_behind: raw.key?("max_commits_behind") ? parse_non_negative_integer(raw["max_commits_behind"], "external_prs.bot_prs.max_commits_behind") : nil
    )
  end

  def parse_merge_train(raw)
    return nil if raw.nil?
    raise ParseError, "merge_train: must be a mapping" unless raw.is_a?(Hash)

    MergeTrainConfig.new(
      failure_policy: parse_string_array(raw["failure_policy"], "merge_train.failure_policy"),
      failure_rungs: parse_merge_train_failure_rungs(raw["failure_rungs"] || raw["failure_ladder"])
    )
  end

  def parse_merge_train_failure_rungs(raw)
    values =
      case raw
      when nil then []
      when String then [ raw ]
      when Array then raw
      else raise ParseError, "merge_train.failure_rungs: must be a rung string or an array of rung strings"
      end

    rungs = values.map { |value| value.to_s.strip }.reject(&:empty?).uniq
    invalid = rungs - %w[multisect]
    raise ParseError, "merge_train.failure_rungs: must contain only multisect" if invalid.any?

    rungs
  end

  def parse_external_prs_ingest(raw)
    raw ||= {}
    raise ParseError, "external_prs.ingest: must be a mapping" unless raw.is_a?(Hash)

    ExternalPrsIngestConfig.new(
      enabled: ActiveModel::Type::Boolean.new.cast(raw["enabled"]) || false,
      unknown: raw.fetch("unknown", DEFAULT_EXTERNAL_PR_UNKNOWN_ACTION).to_s.strip.presence,
      syrus_job_export: raw.fetch("syrus_job_export", DEFAULT_EXTERNAL_PR_JOB_EXPORT_ACTION).to_s.strip.presence,
      syrus_branch_export: raw.fetch("syrus_branch_export", DEFAULT_EXTERNAL_PR_BRANCH_EXPORT_ACTION).to_s.strip.presence
    )
  end

  def parse_non_negative_integer(raw, label)
    value = Integer(raw)
    raise ParseError, "#{label}: must not be negative" if value.negative?

    value
  rescue ArgumentError, TypeError
    raise ParseError, "#{label}: must be an integer"
  end

  def remember_unique_name!(seen, name, label)
    raise ParseError, "#{label}.name: #{name.inspect} is duplicated" if seen.include?(name)

    seen << name
  end
end
