require "yaml"
require "set"
require "digest/sha1"

module WorkEngine
  module Simulation
    class ScenarioLoader
      World = Data.define(:name, :repository, :user, :jobs_by_key, :epics_by_key, :work_intents_by_key, :outcomes, :events, :expectations, :success_states, :wait_states, :reconciler, :runner, :runtime, :max_ticks, :invariants, :git_world)
      REPOSITORY_UPDATE_KEYS = %w[
        auto_merge_enabled main_branch_health_enabled main_branch_repair_enabled
        main_branch_repair_blocks_work landing_paused pr_check_gate
        distributed_workflow_dag_enabled landing_concurrency worker_environment_requirements
        trust_clean_rebase_grade
      ].freeze
      JOB_UPDATE_KEYS = %w[
        state priority closure_reason pr_number branch_name pr_checks_state pr_checks_sha
        pr_checks_base_sha pr_checks_failing_names
        commits_behind_base manual_paused approved_at approved_via landed_sha
        external_pr_number external_pr_author external_pr_fork mergeability_base_sha
        mergeability_head_sha mergeability_checked_at github_mergeable github_mergeable_state
        local_mergeable local_mergeable_state
        triaging_reason classifier_attempts created_at updated_at runaway_protection
        needs_attention needs_attention_reason
      ].freeze
      WORKFLOW_UPDATE_KEYS = %w[
        worker_hostname worker_storage_key started_at finished_at cleaned_up_at created_at
        failure_reason
      ].freeze

      def self.load!(path) = new(path).load!

      def initialize(path)
        @path = Pathname(path)
      end

      def load!
        raise ArgumentError, "simulation scenario not found: #{path}" unless path.file?

        data = YAML.safe_load(path.read, permitted_classes: [ Symbol ], aliases: false).to_h
        validate_acyclic_dependencies!(data)
        git_world = build_git_world(data["git"], default_branch: data.dig("repository", "default_branch") || "main")
        data = substitute_git_refs(data.except("git"), git_world) if git_world

        ActiveRecord::Base.transaction(requires_new: true) do
          user = create_user!(data.fetch("user", {}))
          reset_global_configuration!
          configure_features!(data.fetch("features", {}))
          configure_plugins!(data.fetch("plugins", {}))
          configure_app_settings!(data.fetch("app_settings", {}))
          seed_provider_availability!(user)
          repository = create_repository!(user, data.fetch("repository", {}))
          create_main_branch_health_checks!(repository, data.fetch("main_branch_health_checks", []))
          epics = create_epics!(user, repository, data.fetch("epics", {}))
          jobs = create_jobs!(user, repository, epics, data.fetch("jobs", {}))
          create_stack_parent_links!(jobs, data.fetch("jobs", {}))
          create_epic_dependencies!(epics, data.fetch("epics", {}))
          create_job_dependencies!(jobs, epics, data.fetch("jobs", {}))
          create_workflows!(jobs, data.fetch("jobs", {}))
          create_grader_conclusions!(repository, jobs, data.fetch("grader_conclusions", []))
          create_auto_retry_attempts!(jobs, data.fetch("auto_retry_attempts", {}))
          create_merge_trains!(repository, epics, jobs, data.fetch("merge_trains", {}))
          work_intents = create_standalone_work!(repository, user, jobs, data.fetch("work_intents", {}), data.fetch("work_units", {}))
          seed_git_world_pull_requests!(git_world, jobs, data.fetch("jobs", {})) if git_world

          World.new(
            name: data.fetch("name", path.basename(".yml").to_s),
            repository: repository,
            user: user,
            jobs_by_key: jobs,
            epics_by_key: epics,
            work_intents_by_key: work_intents,
            outcomes: data.fetch("outcomes", {}),
            events: data.fetch("events", []),
            expectations: data.fetch("expect", {}),
            success_states: data.fetch("success_states", {}),
            wait_states: data.fetch("wait_states", {}),
            reconciler: data.fetch("reconciler", {}),
            runner: data.fetch("runner", {}),
            runtime: data.fetch("runtime", {}),
            max_ticks: data["max_ticks"],
            invariants: data.fetch("invariants", {}),
            git_world: git_world
          )
        end
      end

      private

      attr_reader :path

      def reset_global_configuration!
        reset_app_settings!
        Feature.update_all(enabled: false)
        Feature.clear_enabled_cache!
      end

      def reset_app_settings!
        setting = AppSetting.current.reload
        defaults = AppSetting.column_defaults.except("id", "created_at", "updated_at")
        setting.assign_attributes(defaults)
        setting.polling_paused = AppSetting.boot_polling_paused_default
        setting.save!(validate: false)
      end

      # Placeholder provider credentials matter: agent providers check auth
      # before they consult the injected runner seam, so a credential-less
      # simulated user makes every inline Judgment call (PrCommentIngester's
      # actionable classification, for one) fail at the auth preflight. Since
      # classification fails CLOSED, that silently drops injected review
      # comments and a PR-feedback scenario stalls for a reason unrelated to
      # what it tests. These values are never used to reach a provider -- the
      # runner seam answers first (see Runner#with_stubbed_judgment_runner).
      # `provider_availability_pause_thresholds` sets the low-usage pause
      # thresholds; `provider_routing_rules` creates user-scoped routing rules,
      # in order, from the attributes the routing rules API takes (`trigger`,
      # `conditions`, `action`, ...).
      def create_user!(attrs)
        user = User.create!(
          email_address: attrs.fetch("email", "simulation-#{SecureRandom.hex(6)}@example.com"),
          password: attrs.fetch("password", "supersecret"),
          agent_provider: attrs.fetch("agent_provider", "codex"),
          github_handle: attrs["github_handle"],
          codex_api_key: attrs.fetch("codex_api_key", "simulation-codex-key"),
          claude_oauth_token: attrs.fetch("claude_oauth_token", "simulation-claude-token"),
          provider_availability_pause_thresholds: attrs["provider_availability_pause_thresholds"]
        )
        Array(attrs["provider_routing_rules"]).each_with_index do |rule, index|
          ProviderRoutingRule.create!(
            rule.to_h.merge("scope_type" => "user", "scope_id" => user.id, "position" => index + 1)
          )
        end
        user
      end

      # The placeholder credentials in create_user! are only safe while every
      # provider fact a scenario can observe is injected as data. One was not:
      # the admission path asks each provider to refresh stale usage, and the
      # Claude probe answers that by POSTing to api.anthropic.com. So a
      # simulation run made a live API call with the placeholder token, stored
      # the 401 it got back as auth_error evidence, and blocked admission for a
      # reason no scenario had declared -- which made a scenario's outcome
      # depend on the credentials of the machine running it.
      #
      # Seed a fresh probe result per provider instead. It answers the
      # staleness check, so no request is made, and it gives every provider a
      # declared starting state that a scenario's own usage events override by
      # being observed later.
      def seed_provider_availability!(user)
        User.agent_providers.each do |provider|
          ProviderAvailabilityEvidence.create!(
            user: user,
            provider: provider,
            account_id: user.default_provider_account(provider)&.public_id,
            status: "available",
            source: ProviderAvailabilityEvidence::PROBE_SOURCES.first,
            observed_at: Time.current
          )
        end
      end

      def configure_app_settings!(attrs)
        attrs = attrs.to_h
        return if attrs.blank?

        AppSetting.current.update!(attrs.slice(*AppSetting.column_names))
      end

      def configure_features!(attrs)
        attrs.to_h.each do |slug, enabled|
          Feature.find_or_initialize_by(slug: slug.to_s).tap do |feature|
            feature.category ||= "Simulation"
            feature.name ||= slug.to_s.humanize
            feature.enabled = enabled == true
            feature.save!
          end
        end
        Feature.clear_enabled_cache!
      end

      def configure_plugins!(attrs)
        attrs.to_h.each do |name, enabled|
          PluginRecord.find_or_create_by!(name: name.to_s).update!(
            enabled: enabled == true,
            disableable: true
          )
        end
        Syrus::PluginRegistry.clear_plugin_record_cache! if attrs.present?
      end

      def create_repository!(user, attrs)
        owner = attrs.fetch("owner", "simulation")
        name = attrs.fetch("name", "repo-#{SecureRandom.hex(4)}")
        if Rails.env.test? && owner.start_with?("simulation")
          Repository.where(owner: owner, name: name).find_each(&:destroy!)
        end

        repository = Repository.create!(
          user: user,
          owner: owner,
          name: name,
          default_branch: attrs.fetch("default_branch", "main")
        )
        updates = attrs.slice(*REPOSITORY_UPDATE_KEYS)
        repository.update!(updates) if updates.present?
        repository
      end

      def create_epics!(user, repository, definitions)
        definitions.each_with_object({}) do |(key, attrs), result|
          result[key.to_s] = Epic.create!(
            user: user,
            repository: repository,
            title: attrs.fetch("title", key.to_s.humanize),
            state: attrs.fetch("state", "in_progress")
          )
        end
      end

      def create_main_branch_health_checks!(repository, definitions)
        Array(definitions).each_with_index do |attrs, index|
          BaseBranchHealth.checks.create!(
            repository: repository,
            sha: attrs.fetch("sha"),
            checked_at: parse_optional_time(attrs["checked_at"]) || (Time.current - (definitions.length - index).minutes),
            source: attrs.fetch("source", "ci_poll"),
            ci_health: attrs.fetch("ci_health", "unknown"),
            grader_health: attrs.fetch("grader_health", repository.grader_health),
            ci_failed_checks: attrs["ci_failed_checks"],
            grader_failed_names: attrs["grader_failed_names"]
          )
        end
      end

      def create_jobs!(user, repository, epics, definitions)
        issue_number = 10_000
        definitions.each_with_object({}) do |(key, attrs), result|
          epic = epics[attrs["epic"].to_s] if attrs["epic"].present?
          job = Job.create!(
            user: user,
            owner_user: user,
            repository: repository,
            epic: epic,
            kind: attrs.fetch("kind", "issue"),
            issue_number: attrs.key?("issue_number") ? attrs["issue_number"] : (issue_number += 1),
            issue_title: attrs.fetch("title", key.to_s.humanize),
            issue_body: attrs.fetch("body", "Synthetic work-engine simulation job #{key}."),
            state: "closed",
            agent_provider: attrs.fetch("agent_provider", user.agent_provider)
          )
          job.update_columns(job_updates(attrs))
          result[key.to_s] = job.reload
        end
      end

      def job_updates(attrs)
        updates = { "state" => attrs.fetch("state", "queued") }
        JOB_UPDATE_KEYS.each do |key|
          updates[key] = attrs[key] if attrs.key?(key)
        end
        updates["approved_at"] = Time.zone.parse(updates["approved_at"]) if updates["approved_at"].present?
        # A seeded approved or landing Job was approved by someone: record it
        # the way Job#approve! does, unless the scenario says otherwise (a key
        # given explicitly, even blank, is kept as written).
        if %w[approved landing].include?(updates["state"])
          updates["approved_via"] = "operator" unless attrs.key?("approved_via")
          updates["approved_at"] = Time.current unless attrs.key?("approved_at")
        end
        updates["created_at"] = Time.zone.parse(updates["created_at"]) if updates["created_at"].present?
        updates["updated_at"] = Time.zone.parse(updates["updated_at"]) if updates["updated_at"].present?
        updates["mergeability_checked_at"] = Time.zone.parse(updates["mergeability_checked_at"]) if updates["mergeability_checked_at"].present?
        updates
      end

      def create_epic_dependencies!(epics, definitions)
        definitions.each do |key, attrs|
          epic = epics.fetch(key.to_s)
          Array(attrs["depends_on"]).each do |dependency_key|
            EpicDependency.create!(
              epic: epic,
              depends_on_epic: epics.fetch(dependency_key.to_s),
              derived: false
            )
          end
        end
      end

      def create_job_dependencies!(jobs, epics, definitions)
        definitions.each do |key, attrs|
          job = jobs.fetch(key.to_s)
          Array(attrs["depends_on"]).each do |dependency|
            case dependency.to_s
            when /\Ajob:(.+)\z/
              JobDependency.create!(job: job, depends_on_job: jobs.fetch(Regexp.last_match(1)), source: "manual")
            when /\Aepic:(.+)\z/
              JobDependency.create!(job: job, depends_on_epic: epics.fetch(Regexp.last_match(1)), source: "manual")
            else
              JobDependency.create!(job: job, depends_on_job: jobs.fetch(dependency.to_s), source: "manual")
            end
          end
        end
      end

      def create_stack_parent_links!(jobs, definitions)
        definitions.each do |key, attrs|
          parent_key = attrs["parent_job"]
          next if parent_key.blank?

          jobs.fetch(key.to_s).update!(parent_job: jobs.fetch(parent_key.to_s))
        end
      end

      def create_workflows!(jobs, definitions)
        # `workflows:` seeds a Job's history in order (an earlier failed
        # attempt, then the current one); `workflow:` is the one-workflow form.
        definitions.each do |key, attrs|
          configs = Array(attrs["workflows"]) + [ attrs["workflow"] ].compact
          configs.each { |workflow_config| create_workflow!(jobs.fetch(key.to_s), workflow_config) }
        end
      end

      def create_workflow!(job, workflow_config)
        workflow = if workflow_config["template"] == true
          WorkUnits::Launcher.instantiate(kind: workflow_config.fetch("kind", "initial"), job: job).tap do |instantiated|
            workflow_artifacts(workflow_config).each { |key, value| instantiated.set_artifact!(key, value) }
          end
        else
          create_manual_workflow!(job, workflow_config)
        end

        workflow.update_columns(workflow_updates(workflow, workflow_config))
        sync_work_unit_state!(workflow, workflow_config)
      end

      # A scenario may give a landing validation the files its grade selected
      # (`changed_files:`) instead of their fingerprint. The grade records only
      # the fingerprint, so that is what the artifact gets -- computed as the
      # grade computes it, so a scripted rebase can be compared with it.
      def workflow_artifacts(config)
        config.fetch("artifacts", {}).to_h.to_h do |key, value|
          next [ key, value ] unless key.to_s == LandingValidationCache::ARTIFACT_KEY && value.is_a?(Hash) && value.key?("changed_files")

          fingerprint = LandingValidationCache.changed_files_fingerprint(value["changed_files"])
          [ key, value.except("changed_files").merge("changed_files_fingerprint" => fingerprint) ]
        end
      end

      def workflow_updates(workflow, attrs)
        updates = { "state" => attrs.fetch("state", workflow.state) }
        WORKFLOW_UPDATE_KEYS.each do |key|
          next unless attrs.key?(key)

          updates[key] = key.end_with?("_at") ? parse_optional_time(attrs[key]) : attrs[key]
        end
        updates
      end

      def create_grader_conclusions!(repository, jobs, definitions)
        Array(definitions).each do |attrs|
          job = jobs.fetch(attrs.fetch("job").to_s)
          workflow = attrs["workflow"].present? ? workflow_by_key(job, attrs.fetch("workflow")) : job.workflows.order(:created_at).last
          step = attrs["step"].present? ? step_by_key(workflow, attrs.fetch("step")) : nil
          run = attrs["run"].present? ? run_by_key(workflow, attrs.fetch("run")) : step&.runs&.order(:created_at)&.last
          GraderConclusion.create!(
            repository: repository,
            job: job,
            workflow: workflow,
            step: step,
            run: run,
            commit_sha: attrs.fetch("commit_sha"),
            grader_fingerprint: attrs.fetch("grader_fingerprint"),
            grader_name: attrs.fetch("grader_name"),
            required: attrs.key?("required") ? attrs["required"] : true,
            status: attrs.fetch("status"),
            exit_code: attrs["exit_code"],
            timed_out: attrs.fetch("timed_out", false),
            checked_at: parse_optional_time(attrs["checked_at"]) || Time.current,
            metadata: attrs.fetch("metadata", {})
          )
        end
      end

      def workflow_by_key(job, key)
        workflows = job.workflows.order(:created_at, :id).to_a
        return workflows.fetch(Integer(key)) if key.to_s.match?(/\A\d+\z/)

        workflows.find { |workflow| workflow.trigger_kind == key.to_s } ||
          raise(KeyError, "workflow #{key.inspect} not found for #{job.slug}")
      end

      def step_by_key(workflow, key)
        workflow.steps.order(:position, :id).find { |step| step_key_matches?(step, key) } ||
          raise(KeyError, "step #{key.inspect} not found for Workflow ##{workflow.id}")
      end

      def run_by_key(workflow, key)
        step_by_key(workflow, key).runs.order(:created_at, :id).last ||
          raise(KeyError, "run for step #{key.inspect} not found for Workflow ##{workflow.id}")
      end

      def step_key_matches?(step, key)
        key = key.to_s
        return true if step.kind == key

        details = step.details.to_h
        step.kind == "grader" && [ details["name"], "grader:#{details['name']}" ].include?(key)
      end

      def create_merge_trains!(repository, epics, jobs, definitions)
        definitions.each do |key, attrs|
          epic = epics[attrs["epic"].to_s] if attrs["epic"].present?
          train = MergeTrain.create!(
            epic: epic,
            repository: repository,
            priority: attrs["priority"],
            base_branch: attrs.fetch("base_branch", repository.default_branch),
            integration_branch: attrs.fetch("integration_branch", "syrus/simulated-merge-train-#{key}"),
            state: attrs.fetch("state", "succeeded"),
            failure_reason: attrs["failure_reason"],
            integration_sha: attrs["integration_sha"] || simulated_sha("merge-train", key)
          )
          train.update_columns(
            created_at: parse_optional_time(attrs["created_at"]) || 5.minutes.ago,
            updated_at: parse_optional_time(attrs["updated_at"]) || parse_optional_time(attrs["created_at"]) || 5.minutes.ago,
            finished_at: attrs.key?("finished_at") ? parse_optional_time(attrs["finished_at"]) : (train.terminal? ? 1.minute.ago : nil)
          )
          create_merge_train_members!(train, jobs, attrs.fetch("members", []))
          attach_merge_train_to_workflow!(train, jobs, attrs)
          create_landed_commits!(epics, jobs, train, attrs.fetch("landed_commits", {}))
        end
      end

      def attach_merge_train_to_workflow!(train, jobs, attrs)
        workflow_job_key = attrs["workflow_job"]
        return if workflow_job_key.blank?

        workflow = jobs
          .fetch(workflow_job_key.to_s)
          .workflows
          .where(trigger_kind: "merge_train")
          .order(:id)
          .last
        raise ArgumentError, "merge train #{train.id} could not find merge_train workflow on #{workflow_job_key}" unless workflow

        workflow.set_artifact!("merge_train_id", train.id)
      end

      def create_merge_train_members!(train, jobs, definitions)
        definitions.each_with_index do |entry, index|
          attrs = entry.is_a?(Hash) ? entry : { "job" => entry }
          MergeTrainMember.create!(
            merge_train: train,
            job: jobs.fetch(attrs.fetch("job").to_s),
            position: attrs.fetch("position", index),
            state: attrs.fetch("state", "failed"),
            reason: attrs["reason"]
          )
        end
      end

      def create_landed_commits!(epics, jobs, train, definitions)
        Array(definitions["epic"]).each_with_index do |attrs, index|
          LandedCommit.create!(
            landable: train.epic || epics.fetch(attrs.fetch("epic").to_s),
            sha: attrs["sha"] || simulated_sha("epic-landed", "#{train.id}-#{index}"),
            kind: attrs.fetch("kind", "integration_merge"),
            position: attrs.fetch("position", index),
            created_at: parse_optional_time(attrs["created_at"]) || train.finished_at
          )
        end
        definitions.fetch("jobs", {}).each do |job_key, commits|
          Array(commits).each_with_index do |attrs, index|
            LandedCommit.create!(
              landable: jobs.fetch(job_key.to_s),
              sha: attrs["sha"] || simulated_sha("job-landed", "#{job_key}-#{train.id}-#{index}"),
              kind: attrs.fetch("kind", "implementation"),
              position: attrs.fetch("position", index),
              created_at: parse_optional_time(attrs["created_at"]) || train.created_at + 1.second
            )
          end
        end
      end

      def create_manual_workflow!(job, config)
        workflow = Workflow.new(
          job: job,
          user: job.user,
          trigger_kind: config.fetch("kind", "initial"),
          agent_provider: config.fetch("agent_provider", job.agent_provider),
          priority: job.priority,
          state: "queued",
          chain_template: config["chain_template"] || Array(config["steps"]).map { |step| { "type" => "step", "kind" => step.fetch("kind") } },
          artifacts: workflow_artifacts(config)
        )
        workflow.save!(validate: false)
        if config.key?("workspace_lifecycle_state")
          workflow.update_columns(workspace_lifecycle_state: config["workspace_lifecycle_state"])
        end
        workflow.update_columns(created_at: parse_optional_time(config["created_at"])) if config["created_at"].present?
        step_configs = Array(config.fetch("steps"))
        step_keys = {}
        steps = step_configs.each_with_index.map do |step_config, index|
          kind = step_config.fetch("kind")
          Step.create!(
            workflow: workflow,
            kind: kind,
            position: step_config.fetch("position", index),
            state: step_config.fetch("state", "queued"),
            iteration: step_config.fetch("iteration", 1),
            loop_id: step_config["loop_id"],
            placement_policy: step_config["placement_policy"] || Step::Kind.fetch(kind).placement_policy_for(job.repository),
            details: step_config.fetch("details", {})
          ).tap do |step|
            step_keys[step_config["key"].to_s] = step if step_config["key"].present?
            step.update_columns(created_at: parse_optional_time(step_config["created_at"])) if step_config["created_at"].present?
            run_configs = step_config.key?("runs") ? Array(step_config["runs"]) : [step_config["run"]].compact
            run_configs.each { |run_config| create_run!(job, workflow, step, run_config) }
          end
        end
        steps.each_cons(2) do |step, next_step|
          step.update!(next_step: next_step)
          next_step.update!(depends_on_ids: [ step.id ]) unless next_step.depends_on_ids.present?
        end
        step_configs.zip(steps).each do |step_config, step|
          if step_config.key?("depends_on")
            step.update!(depends_on_ids: Array(step_config["depends_on"]).map { |key| step_keys.fetch(key.to_s).id })
          elsif step_config.key?("depends_on_ids")
            step.update_columns(depends_on_ids: step_config["depends_on_ids"])
          end
          if step_config.key?("next_step")
            next_step = step_config["next_step"].present? ? step_keys.fetch(step_config["next_step"].to_s) : nil
            step.update!(next_step: next_step)
          end
        end
        attach_work_unit!(job, workflow, config)
        workflow
      end

      def create_run!(job, workflow, step, config)
        Run.create!(
          job: job,
          step: step,
          trigger_kind: workflow.trigger_kind,
          agent_provider: config.fetch("agent_provider", workflow.agent_provider),
          state: "skipped",
          agent_outcome: config["agent_outcome"],
          started_at: config["started_at"] ? Time.zone.parse(config.fetch("started_at")) : nil,
          finished_at: config["finished_at"] ? Time.zone.parse(config.fetch("finished_at")) : nil
        ).tap do |run|
          updates = { state: config.fetch("state", "queued") }
          updates[:head_sha] = config["head_sha"] if config["head_sha"].present?
          updates[:base_sha] = config["base_sha"] if config["base_sha"].present?
          run.update_columns(updates)
          run.update_columns(created_at: parse_optional_time(config["created_at"])) if config["created_at"].present?
          run.update_columns(updated_at: parse_optional_time(config["updated_at"])) if config["updated_at"].present?
          create_run_checkpoint!(run, config["checkpoint"]) if config["checkpoint"]
          diagnostic = config["diagnostic"]
          if diagnostic
            RunDiagnostic.create!(
              run: run,
              error_class: diagnostic["error_class"],
              error_message: diagnostic["error_message"],
              problem_code: diagnostic["problem_code"],
              problem_evidence: diagnostic.fetch("problem_evidence", {})
            )
          end
          classification = config["classification"]
          if classification
            RunFailureClassification.create!(
              run: run,
              classification: classification.fetch("classification"),
              retryable: classification.fetch("retryable"),
              confidence: classification.fetch("confidence", 1.0),
              reason: classification.fetch("reason", "Seeded simulation classification."),
              classified_at: parse_optional_time(classification["classified_at"]) || Time.current
            )
          end
          create_host_admission_deferral!(workflow, run, config["host_admission_deferral"]) if config["host_admission_deferral"].present?
          Array(config["spawned_processes"]).each do |process|
            SpawnedProcess.create!(
              run: run,
              workflow: workflow,
              kind: process.fetch("kind", "agent"),
              command: process.fetch("command", "#{process.fetch("kind", "agent")} command"),
              hostname: process.fetch("hostname", "simulation-worker"),
              pid: process["pid"],
              pgid: process["pgid"],
              started_at: parse_optional_time(process["started_at"]) || run.started_at || Time.current,
              last_chunk_at: parse_optional_time(process["last_chunk_at"]),
              finished_at: parse_optional_time(process["finished_at"]),
              outcome: process["outcome"]
            )
          end
          create_solid_queue_state!(run, config["solid_queue"]) if config["solid_queue"].present?
          # The Run's executing thread is hung: the simulator never drives it,
          # so only the reconciler can notice and recover it.
          run.update_columns(artifacts: run.artifacts.to_h.merge(Runner::WEDGED_RUN_ARTIFACT => true)) if config["wedged"] == true
        end
      end

      def create_host_admission_deferral!(workflow, run, config)
        attrs = config.to_h
        workflow.set_artifact!(
          "run_host_admission",
          attrs.merge(
            "action" => attrs.fetch("action", "defer"),
            "reason" => attrs.fetch("reason", "local_worker_pressure_critical"),
            "run_id" => run.id,
            "step_id" => run.step_id,
            "workflow_id" => workflow.id,
            "deferral_count" => attrs.fetch("deferral_count", RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET),
            "deferral_budget" => attrs.fetch("deferral_budget", RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET)
          )
        )
      end

      def create_solid_queue_state!(run, config)
        clear_solid_queue_tables_once!

        attrs = config.to_h
        created_at = parse_optional_time(attrs["created_at"]) || Time.current
        queue_job = SolidQueue::Job.create!(
          class_name: "RunJob",
          queue_name: attrs.fetch("queue_name", "runs"),
          priority: attrs.fetch("priority", 10),
          arguments: { "arguments" => [ run.id ] },
          scheduled_at: parse_optional_time(attrs["scheduled_at"]),
          created_at: created_at,
          updated_at: created_at
        )

        SolidQueue::ReadyExecution.where(job: queue_job).delete_all unless attrs["ready"] == true
        SolidQueue::ScheduledExecution.where(job: queue_job).delete_all unless queue_job.scheduled_at
        SolidQueue::ClaimedExecution.where(job: queue_job).delete_all unless attrs["claimed"] == true
        SolidQueue::FailedExecution.where(job: queue_job).delete_all unless attrs["failed"] == true

        if attrs["ready"] == true
          SolidQueue::ReadyExecution.find_or_create_by!(job: queue_job) do |execution|
            execution.priority = queue_job.priority
            execution.queue_name = queue_job.queue_name
            execution.created_at = created_at
          end
        end

        if queue_job.scheduled_at
          SolidQueue::ScheduledExecution.find_or_create_by!(job: queue_job) do |execution|
            execution.priority = queue_job.priority
            execution.queue_name = queue_job.queue_name
            execution.scheduled_at = queue_job.scheduled_at
            execution.created_at = created_at
          end
        end

        if attrs["claimed"] == true
          process = SolidQueue::Process.create!(
            hostname: attrs.fetch("hostname", "simulation-worker"),
            kind: "worker",
            last_heartbeat_at: parse_optional_time(attrs["process_heartbeat_at"]) || Time.current,
            # A worker holding a claim on a queue plainly consumes that queue,
            # so advertise it. With empty metadata the queue read as dead to
            # InstanceVersion.worker_queue_live?, which meant a scenario could
            # not express the shape production actually produced: an ancient
            # claim held by a worker that looks perfectly healthy.
            metadata: { "queues" => [ "runs", "merges", queue_job.queue_name ].uniq },
            name: attrs.fetch("process_name", "simulation-worker:1"),
            pid: attrs.fetch("pid", 12_345),
            created_at: created_at
          )
          SolidQueue::ClaimedExecution.find_or_create_by!(job: queue_job) do |execution|
            execution.process_id = process.id
            execution.created_at = created_at
          end
        end

        if attrs["failed"] == true
          SolidQueue::FailedExecution.find_or_create_by!(job: queue_job) do |execution|
            execution.error = attrs.fetch("error", "simulated queue failure")
            execution.created_at = created_at
          end
        end
      end

      def clear_solid_queue_tables_once!
        return if @solid_queue_tables_cleared

        WorkEngine::Simulation::SolidQueueBootstrap.clear!
        @solid_queue_tables_cleared = true
      end

      def create_run_checkpoint!(run, config)
        attrs = config.is_a?(Hash) ? config : {}
        sha = attrs["commit_sha"].presence || run.head_sha.presence || simulated_sha("checkpoint", run.id)
        RunCheckpoint.create!(
          run: run,
          workflow: run.workflow,
          step: run.step,
          job: run.job,
          repository: run.job.repository,
          user: run.job.user,
          step_kind: run.step.kind,
          commit_sha: sha,
          base_sha: attrs["base_sha"].presence || run.base_sha.presence || simulated_sha("checkpoint-base", run.id),
          remote_ref: attrs["remote_ref"].presence || RunCheckpoint.remote_ref_for(run),
          status: attrs.fetch("status", "published"),
          published_at: parse_optional_time(attrs["published_at"]) || Time.current
        )
      end

      def create_auto_retry_attempts!(jobs, definitions)
        definitions.each_value do |attrs|
          job = jobs.fetch(attrs.fetch("job").to_s)
          workflow = workflow_for_auto_retry_attempt(job, attrs)
          run = run_for_auto_retry_attempt(workflow, attrs)
          attempt = AutoRetryAttempt.create!(
            job: job,
            workflow: workflow,
            run: run,
            agent_provider: attrs.fetch("agent_provider", workflow.agent_provider),
            failure_classification: attrs.fetch("failure_classification"),
            retry_kind: attrs.fetch("retry_kind", "failed_step"),
            attempt_number: attrs.fetch("attempt_number", 1),
            scheduled_at: parse_optional_time(attrs["scheduled_at"]) || Time.current,
            performed_at: parse_optional_time(attrs["performed_at"]),
            skipped_reason: attrs["skipped_reason"],
            skipped_reason_code: attrs["skipped_reason_code"]
          )
          # A WAIT hands its rung back when it settles, as it does in
          # production: replay the skip through the same path.
          if attrs["skip_disposition"] == AutoRetryAttempt::WAIT_DISPOSITION
            attempt.update_columns(skipped_reason: nil, skip_disposition: nil)
            attempt.skip!(attrs.fetch("skipped_reason"), disposition: AutoRetryAttempt::WAIT_DISPOSITION)
          end
        end
      end

      def workflow_for_auto_retry_attempt(job, attrs)
        if attrs["workflow_id"].present?
          return job.workflows.find(attrs.fetch("workflow_id"))
        end

        scope = job.workflows
        scope = scope.where(trigger_kind: attrs["workflow_kind"]) if attrs["workflow_kind"].present?
        # `workflow_index:` picks one Workflow of a `workflows:` history by
        # position (0 = the oldest), for an attempt answering an older one.
        if attrs.key?("workflow_index")
          return scope.reorder(:id).offset(attrs.fetch("workflow_index").to_i).first ||
            raise(ArgumentError, "auto_retry_attempt for #{job.slug} has no workflow at index #{attrs['workflow_index']}")
        end
        scope.order(:id).last || raise(ArgumentError, "auto_retry_attempt for #{job.slug} has no workflow")
      end

      def run_for_auto_retry_attempt(workflow, attrs)
        if attrs["run_id"].present?
          return workflow.runs.find(attrs.fetch("run_id"))
        end

        scope = workflow.runs
        if attrs["step_kind"].present?
          scope = scope.joins(:step).where(steps: { kind: attrs["step_kind"] })
        end
        scope.order(:id).last || raise(ArgumentError, "auto_retry_attempt for #{workflow.slug} has no run")
      end

      def attach_work_unit!(job, workflow, config)
        kind = config.dig("work_unit", "kind") || workflow.trigger_kind
        from_definition = config.dig("work_unit", "from_definition") == true
        definition = WorkDefinitions.for(kind) if from_definition
        artifacts = workflow.artifacts.to_h
        members = from_definition ? definition.members_for(job: job, artifacts: artifacts) : [ job ]
        definition_scope = definition&.scope_for(job: job, artifacts: artifacts)
        scope_type = config.dig("scope", "type") || definition_scope&.type || "job"
        scope_id = config.dig("scope", "id") || definition_scope&.id || job.id

        intent = WorkIntent.create!(
          kind: kind,
          state: config.dig("intent", "state") || "requested",
          repository: job.repository,
          scope_type: scope_type,
          scope_id: scope_id,
          actor: job.user,
          source_type: "work_engine_simulation"
        )
        unit = WorkUnit.create!(
          work_intent: intent,
          workflow: workflow,
          kind: kind,
          state: config.dig("work_unit", "state") || workflow.state,
          blocked_reason: config.dig("work_unit", "blocked_reason"),
          blocked_details: config.dig("work_unit", "blocked_details") || {},
          blocked_until: parse_optional_time(config.dig("work_unit", "blocked_until")),
          pause_requested: config.dig("work_unit", "pause_requested") == true,
          repository: job.repository,
          scope_type: intent.scope_type,
          scope_id: intent.scope_id
        )
        members.each_with_index do |member_job, index|
          unit.work_unit_members.create!(job: member_job, role: index.zero? ? "primary" : "member")
        end
        if unit.active?
          lock_keys = if from_definition
            definition.lock_keys_for(job: job, member_jobs: members, artifacts: artifacts)
          else
            [ "job:#{job.id}" ]
          end
          lock_keys.each { |lock_key| unit.work_unit_locks.create!(lock_key: lock_key) }
        end
      end

      def sync_work_unit_state!(workflow, config)
        unit = workflow.work_unit
        return unless unit

        updates = { state: config.dig("work_unit", "state") || workflow.state }
        # A template's unit can be seeded blocked, e.g. an operator-paused
        # rebase (`blocked_reason: manual_pause`, `pause_requested: true`).
        if (reason = config.dig("work_unit", "blocked_reason")).present?
          updates.merge!(blocked_reason: reason, blocked_at: Time.current)
        end
        updates[:pause_requested] = true if config.dig("work_unit", "pause_requested") == true
        unit.update_columns(updates)
      end

      def create_standalone_work!(repository, user, jobs, intent_definitions, unit_definitions)
        intents = create_standalone_intents!(repository, user, jobs, intent_definitions)
        create_standalone_units!(repository, jobs, intents, unit_definitions)
        intents
      end

      def create_standalone_intents!(repository, user, jobs, definitions)
        definitions.each_with_object({}) do |(key, attrs), result|
          scope_type, scope_id = scope_for(attrs, jobs)
          result[key.to_s] = WorkIntent.create!(
            kind: attrs.fetch("kind", "initial"),
            state: attrs.fetch("state", "requested"),
            repository: repository,
            scope_type: scope_type,
            scope_id: scope_id,
            actor: user,
            source_type: "work_engine_simulation",
            wait_reason: attrs["wait_reason"],
            wait_until: parse_optional_time(attrs["wait_until"]),
            wait_details: attrs.fetch("wait_details", {})
          ).tap do |intent|
            intent.update_columns(created_at: parse_optional_time(attrs["created_at"])) if attrs["created_at"].present?
          end
        end
      end

      def create_standalone_units!(repository, jobs, intents, definitions)
        definitions.each do |key, attrs|
          intent = intents.fetch(attrs.fetch("intent").to_s)
          scope_type, scope_id = scope_for(attrs, jobs)
          unit = WorkUnit.create!(
            work_intent: intent,
            kind: attrs.fetch("kind", intent.kind),
            state: attrs.fetch("state", "queued"),
            repository: repository,
            scope_type: scope_type,
            scope_id: scope_id,
            blocked_reason: attrs["blocked_reason"],
            blocked_details: attrs.fetch("blocked_details", {}),
            blocked_until: parse_optional_time(attrs["blocked_until"]),
            preemption_reason: attrs["preemption_reason"]
          )
          unit.update_columns(created_at: parse_optional_time(attrs["created_at"])) if attrs["created_at"].present?
          Array(attrs["members"]).each do |member|
            unit.work_unit_members.create!(job: jobs.fetch(member.to_s), role: "primary")
          end
          Array(attrs["locks"]).each do |lock|
            unit.work_unit_locks.create!(lock_key: lock_for(lock, jobs))
          end
        end
      end

      def scope_for(attrs, jobs)
        if attrs["job"].present?
          [ "job", jobs.fetch(attrs.fetch("job").to_s).id ]
        else
          [ attrs.fetch("scope_type", "repository"), attrs.fetch("scope_id", nil) ]
        end
      end

      def lock_for(value, jobs)
        token = value.to_s
        if (match = token.match(/\Ajob:(.+)\z/))
          return "job:#{jobs.fetch(match[1]).id}"
        end

        token
      end

      # The scenario's `git:` block: a commit DAG, branch tips, and options
      # (see README "Git topology and pull requests"). Commits are created in
      # parent order; ids are derived from the scenario's file name and the
      # label, so they are stable across checkouts and processes.
      def build_git_world(config, default_branch:)
        return nil if config.nil?

        config = config.to_h
        world = GitWorld.new(
          seed: path.basename(".yml").to_s,
          default_branch: default_branch,
          delete_branch_on_merge: config.fetch("delete_branch_on_merge", true),
          merge_method: config.fetch("merge_method", "rebase")
        )
        pending = config.fetch("commits", {}).to_h.presence&.to_a || [ [ "root", {} ] ]
        until pending.empty?
          created = pending.select { |_label, attrs| Array(attrs.to_h["parents"]).all? { |parent| world.label_sha(parent) } }
          raise ArgumentError, "git commits with unknown or cyclic parents: #{pending.map(&:first).join(", ")}" if created.empty?

          created.each do |label, attrs|
            attrs = attrs.to_h
            world.commit!(label: label, parents: Array(attrs["parents"]), patch: attrs["patch"], paths: attrs["paths"])
          end
          pending -= created
        end
        config.fetch("branches", {}).each { |branch, ref| world.set_branch!(branch, ref) }
        world.set_branch!(default_branch, world.labels.values.first) unless world.branch?(default_branch)
        world.options = config.slice("post_rebase_validation", "lost_workspaces")
        @git_config = config
        world
      end

      # `git:<label>` anywhere else in the scenario names that commit's id.
      def substitute_git_refs(value, world)
        case value
        when Hash then value.transform_values { |entry| substitute_git_refs(entry, world) }
        when Array then value.map { |entry| substitute_git_refs(entry, world) }
        when /\Agit:(.+)\z/
          label = Regexp.last_match(1)
          world.label_sha(label) || raise(ArgumentError, "unknown git commit label #{label.inspect}")
        else value
        end
      end

      # Every seeded Job with a PR number and a branch the git world knows
      # gets an open PR. Its base is `git.pull_requests.<job>.base`, else the
      # open stack parent's branch, else the default branch. A Job's local
      # workspace starts at `git.checkouts.<job>` (unpublished work), else at
      # its branch tip.
      def seed_git_world_pull_requests!(world, jobs, definitions)
        pull_requests = @git_config.fetch("pull_requests", {}).to_h
        definitions.each_key do |key|
          job = jobs.fetch(key.to_s).reload
          next if job.pr_number.blank? || job.branch_name.blank? || !world.branch?(job.branch_name)

          attrs = pull_requests.fetch(key.to_s, {}).to_h
          parent = job.parent_job
          base = attrs["base"].presence ||
            (parent.branch_name if parent&.open? && parent.branch_name.present? && world.branch?(parent.branch_name)) ||
            job.repository.default_branch
          pr = world.open_pull_request!(
            number: job.pr_number, head_branch: job.branch_name, base_branch: base, job_key: job.id,
            checks: attrs["checks"] || job.pr_checks_state.presence || "passing"
          )
          pr.unknown_reads = attrs.fetch("unknown_reads", 0).to_i
          pr.blocked = attrs.fetch("blocked", false)
          case attrs["state"].to_s
          when "closed" then world.close_pull_request!(pr.number)
          when "merged" then world.merge_pull_request!(pr.number, force: true)
          end
        end
        @git_config.fetch("checkouts", {}).to_h.each do |key, ref|
          job = jobs.fetch(key.to_s)
          world.checkout(job.id, branch: job.branch_name).head = world.resolve!(ref)
        end
      end

      def validate_acyclic_dependencies!(data)
        validate_graph!("epic", data.fetch("epics", {}).transform_values { |attrs| Array(attrs["depends_on"]) })
        validate_graph!("job", data.fetch("jobs", {}).transform_values { |attrs| Array(attrs["depends_on"]).grep_v(/\Aepic:/) })
      end

      def parse_optional_time(value)
        return nil if value.blank?

        Time.zone.parse(value.to_s)
      end

      def simulated_sha(prefix, key)
        Digest::SHA1.hexdigest("#{path}:#{prefix}:#{key}")
      end

      def validate_graph!(label, graph)
        visiting = Set.new
        visited = Set.new
        visit = lambda do |key|
          key = key.to_s.delete_prefix("job:")
          raise ArgumentError, "cyclic #{label} dependency at #{key}" if visiting.include?(key)
          return if visited.include?(key)

          visiting << key
          Array(graph[key]).each { |child| visit.call(child.to_s.delete_prefix("job:")) if graph.key?(child.to_s.delete_prefix("job:")) }
          visiting.delete(key)
          visited << key
        end
        graph.keys.each { |key| visit.call(key) }
      end
    end
  end
end
