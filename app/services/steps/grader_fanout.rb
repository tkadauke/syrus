require "digest"

module Steps
  # Materializes per-grader Steps from .syrus.yml. Runs after each
  # `implement` (or equivalent) Step inside the workflow's grade
  # loop; inserts one `grader` Step per configured grader between
  # itself and the next Step in the chain (which is the
  # `grader_collect` Step that aggregates the iteration's outcome).
  #
  # Why this exists: the chain is built at workflow-instantiate
  # time, before the workspace exists. The list of graders comes
  # from `.syrus.yml` in the cloned repo, which is only readable
  # AFTER Steps::Prepare runs. So the static chain has a placeholder
  # `grader_fanout` Step that, at execution time, reads the plan
  # and dynamically inserts the actual graders. Each grader Step's
  # definition (name, command, description, required, timeout)
  # is snapshotted onto its Step#details — immutable for that Step,
  # immune to `.syrus.yml` evolution.
  class GraderFanout < Base
    include GradeLoopMember

    def self.recovery_loop_role = :start
    CarryForwardResult = Data.define(:reason, :fingerprints, :record_refs)
    ChangedFilesResult = Data.define(:files, :determined?)
    # Written every fanout call (including early-return paths) so
    # Steps::GraderCollect always sees a value scoped to *this* iteration,
    # never a stale entry left over from an earlier one.
    CARRIED_FORWARD_ARTIFACT_KEY = "grade_carried_forward_graders".freeze
    DEDUPLICATED_ARTIFACT_KEY = "grade_deduplicated_graders".freeze
    MATERIALIZATION_LOCK_ERRORS = [
      ActiveRecord::Deadlocked,
      ActiveRecord::LockWaitTimeout
    ].freeze
    MATERIALIZATION_LOCK_RETRY_ATTEMPTS = 3
    TARGET_HEALTH_FORCED_ARTIFACT_KEY = "target_health_forced_targets".freeze
    TARGET_HEALTH_SKIPS_ARTIFACT_KEY = "target_health_skipped_targets".freeze
    SELECTION_EXPLANATIONS_ARTIFACT_KEY = "grader_selection_explanations".freeze
    TARGET_SELECTIONS_ARTIFACT_KEY = "grader_target_selections".freeze

    def call
      Generate.require_verified_landing!(workflow)
      workspace.setup
      workflow.set_artifact!(CARRIED_FORWARD_ARTIFACT_KEY, [])
      workflow.set_artifact!(DEDUPLICATED_ARTIFACT_KEY, [])
      workflow.set_artifact!(TARGET_HEALTH_FORCED_ARTIFACT_KEY, [])
      workflow.set_artifact!(TARGET_HEALTH_SKIPS_ARTIFACT_KEY, [])
      workflow.set_artifact!(SELECTION_EXPLANATIONS_ARTIFACT_KEY, [])
      plan = effective_plan(graph_grade_plan)
      grader_fingerprint = GraderConclusionCache.fingerprint_for_plan(plan, target_graph: target_graph)
      record_plan_source!(plan, grader_fingerprint)
      apply_loop_max_iterations!(plan.max_iterations)

      log("[grader_fanout] source: #{plan.source}")
      log("[grader_fanout] note: #{plan.note}") if plan.note

      ensure_required_unland_grader_selected!(plan.graders)
      if plan.graders.empty?
        record_fanout_outcome!("no_graders_configured")
        log("[grader_fanout] no graders configured — collect Step will pass through")
        return
      end
      log("[grader_fanout] using #{grader_phase} grader phase") unless review_grader_context?

      # Skip graders whose target isn't affected by this PR's diff -- own
      # source scope (when_files_changed) or, transitively, a declared
      # dependency's source scope (TargetGraph#affected).
      changed_files_result = changed_files
      files = changed_files_result.files
      if changed_files_result.determined?
        record_changed_files!(files)
      else
        clear_changed_files!
      end
      matching_files = matching_files_for(files)
      record_implementation_capability_escalation!(matching_files)
      selections = selections_for(plan.graders, matching_files, changed_files_determined: changed_files_result.determined?)
      active_graders = selections.select { |(_g, selection)| selection.affected }.map(&:first)
      log_selections(selections)
      record_target_selection_inputs!(selections) if workflow.work_definition.record_grader_target_selection_inputs?
      record_ci_phase_target_set!(graph_grade_plan, matching_files, changed_files_determined: changed_files_result.determined?)
      ensure_required_unland_grader_selected!(active_graders)
      active_graders = enforce_required_target_health_for_unaffected_graders(active_graders, selections) if enforce_required_target_health_for_unaffected_graders?

      carried_forward = []
      if evidence_driven_landing_repair?
        passed_steps_by_name = prior_passed_steps_by_name
        active_graders, carried_forward = partition_evidence_driven_repair_graders(active_graders, passed_steps_by_name)
        record_carried_forward_graders!(carried_forward, passed_steps_by_name) if carried_forward.any?
      elsif (plan.rerun_only_failed? || retrying_transient_only_failure? || retrying_no_change_repair?) && step.iteration > 1
        passed_steps_by_name = reusable_passed_steps_by_name
        active_graders, carried_forward = if retrying_transient_only_failure?
          partition_transient_retry_graders(active_graders, passed_steps_by_name, reason: "passed before infrastructure-only retry")
        elsif retrying_no_change_repair?
          partition_transient_retry_graders(active_graders, passed_steps_by_name, reason: "passed before no-change repair retry")
        else
          partition_rerun_only_failed_graders(active_graders, passed_steps_by_name)
        end
        if carried_forward.any?
          carried_forward.each do |grader, result|
            reason = if retrying_transient_only_failure?
              "infrastructure-only retry; unchanged inputs"
            elsif retrying_no_change_repair?
              "repair produced no code change; unchanged inputs"
            else
              "rerun_only_failed; #{result.reason}"
            end
            source_iteration = passed_steps_by_name[grader.name]&.iteration || step.iteration - 1
            log("[grader_fanout] skipping #{grader.name} (passed iteration #{source_iteration}; #{reason}) [#{target_label_for(grader)}]")
          end
          record_carried_forward_graders!(carried_forward, passed_steps_by_name)
        end
      end

      active_graders, agentic_rebase_carried = carry_forward_after_agentic_rebase(active_graders, grader_fingerprint)
      carried_forward.concat(agentic_rebase_carried)

      active_graders = skip_reusable_target_health!(active_graders) if target_health_narrowing_applies?
      active_graders = force_prior_unsuccessful_graders(active_graders, plan.graders) if evidence_driven_landing_repair?
      active_graders = force_stack_base_unverified_graders(active_graders, plan.graders, carried_forward)
      active_graders, deduplicated = deduplicate_equivalent_failed_variants(active_graders)
      record_selection_explanations!(plan.graders, selections, active_graders, carried_forward, deduplicated)

      if active_graders.empty?
        record_fanout_outcome!("all_graders_skipped")
        log("[grader_fanout] all graders skipped — collect Step will pass through")
        return
      end

      # A recorded success for this exact head SHA + plan short-circuits the
      # re-run only when it covered every grader active in this invocation.
      if grader_fanout_reuse_enabled? && (cache_hit = reusable_success(grader_fingerprint, active_graders))
        workflow.set_artifact!(
          GraderConclusionCache::ARTIFACT_CACHE_HIT_KEY,
          {
            "commit_sha" => cache_hit.commit_sha,
            "grader_fingerprint" => cache_hit.grader_fingerprint,
            "checked_at" => cache_hit.checked_at&.iso8601,
            "conclusion_id" => cache_hit.id
          }.compact
        )
        record_fanout_outcome!("cached_conclusion")
        log("[grader_fanout] reused successful grader conclusion for #{cache_hit.commit_sha.first(7)} - collect Step will pass through")
        return
      end

      if materialized_grader_steps.exists?
        record_fanout_outcome!("materialized")
        publish_materialized_source_snapshot!
        log("[grader_fanout] grader Steps already materialized for iteration #{step.iteration}; reusing existing Step chain")
        return
      end

      if materialize_grader_steps!(active_graders)
        record_fanout_outcome!("materialized")
        log("[grader_fanout] materialized #{active_graders.size} grader Step(s)")
      end
    end

    private

    def record_fanout_outcome!(outcome)
      step.update!(details: step.details.to_h.merge("grader_fanout_outcome" => outcome))
    end

    def changed_files
      base_ref = changed_files_base_ref
      unless base_ref.present?
        log("[grader_fanout] warning: could not determine changed files: base ref is unavailable")
        return ChangedFilesResult.new(files: [], determined?: false)
      end

      files = GitRunner.new.run("diff", "--name-only", "#{base_ref}...HEAD", chdir: workspace.path.to_s)
        .split("\n").map(&:strip).reject(&:empty?)
      ChangedFilesResult.new(files: files, determined?: true)
    rescue GitRunner::GitError => e
      log("[grader_fanout] warning: could not determine changed files: #{e.message}")
      ChangedFilesResult.new(files: [], determined?: false)
    end

    def changed_files_base_ref
      if workflow.work_definition.landing_validation_child?
        predicted_base_sha = workflow.artifact("predicted_base_sha").presence
        log("[grader_fanout] computing affected landing targets from predicted base #{predicted_base_sha.first(7)}") if predicted_base_sha
        return predicted_base_sha
      end

      context_log = workflow.work_definition.grader_fanout_changed_files_log(workflow)
      log(context_log) if context_log
      workflow.work_definition.grader_fanout_changed_files_base_ref(
        workflow: workflow,
        default_base_ref: default_branch_ref
      )
    end

    def selections_for(graders, matching_files, changed_files_determined:)
      baseline_reason = workflow.work_definition.grader_fanout_baseline_selection_reason(workflow)
      baseline_reason ||= "changed files unavailable" unless changed_files_determined
      return graders.map { |grader| [ grader, baseline_selection_for(grader, baseline_reason) ] } if baseline_reason

      graders.map { |grader| [ grader, target_graph.affected(target_label_for(grader), changed_files: matching_files) ] }
    end

    # The target set main grading will resolve for this same diff. Landing
    # validation runs the landing phase; main runs the CI phase. Persisting the
    # CI-phase resolution here lets LandingValidationManifest name any target
    # main will run that landing did not validate, before the merge.
    def record_ci_phase_target_set!(plan, matching_files, changed_files_determined:)
      return unless LandingGraderPlan::LANDING_TRIGGER_KINDS.include?(workflow.trigger_kind)

      ci_phase = DeliveryPolicy.for(repository: repository).branch_health_grade_phase(repository.default_branch).to_sym
      ci_plan = LandingGraderPlan.effective(plan, trigger_kind: "main_grader", iteration: run.iteration, phase: ci_phase, repository: repository, job: job)
      ci_selections = selections_for(ci_plan.graders, matching_files, changed_files_determined: changed_files_determined)
      workflow.set_artifact!(
        LandingValidationManifest::CI_TARGET_SET_ARTIFACT_KEY,
        {
          "phase" => ci_phase.to_s,
          "targets" => ci_selections.map do |grader, selection|
            {
              "name" => grader.name,
              "target_label" => target_label_for(grader),
              # A grader that opted out of landing parity is main grading's to
              # run: name it as a post-merge delta, never block landing on it.
              "required" => grader.required && LandingGraderPlan.landing_parity?(grader),
              "affected" => selection.affected,
              "reason" => selection.reason,
              "target_fingerprints" => target_fingerprints_for(grader).to_h
            }
          end
        }
      )
    rescue StandardError => e
      workflow.set_artifact!(LandingValidationManifest::CI_TARGET_SET_ARTIFACT_KEY, { "unavailable" => "#{e.class}: #{e.message}".first(300), "targets" => [] })
      log("[grader_fanout] could not resolve CI-phase target set for parity manifest: #{e.class}: #{e.message}")
    end

    def ensure_required_unland_grader_selected!(graders)
      return unless grader_phase == :unland
      return if graders.any?(&:required)

      message = "unland validation selected no required grader; configure at least one required unland grader whose when_files_changed scope matches, preferably an unconditional smoke grader"
      record_fanout_outcome!("unland_required_grader_unavailable")
      log("[grader_fanout] configuration unavailable: #{message}")
      raise StepFailed, message
    end

    def baseline_selection_for(grader, reason)
      target = target_graph.target(target_label_for(grader))
      TargetGraph::Selection.new(
        target: target,
        affected: true,
        reason: reason
      )
    end

    def record_target_selection_inputs!(selections)
      entries = selections.map do |grader, selection|
        fingerprints = target_fingerprints_for(grader)
        {
          "name" => grader.name,
          "display_name" => grader.display_name,
          "required" => grader.required,
          "target_label" => target_label_for(grader),
          "capabilities" => target_capabilities_for(grader),
          "affected" => selection.affected,
          "reason" => selection.reason,
          "target_fingerprints" => fingerprints.to_h
        }
      end
      workflow.set_artifact!(TARGET_SELECTIONS_ARTIFACT_KEY, entries)
      step.update!(details: step.details.to_h.merge(TARGET_SELECTIONS_ARTIFACT_KEY => step_detail_entries(entries)))
    end

    # Explains each SELECTED grader by name and target label, then collapses
    # every unaffected target into one summary line.
    #
    # One line per evaluated target is what made this step slow. A monorepo
    # evaluates well over a hundred targets and skips most of them, and every
    # `log` call is a synchronous insert into a `job_logs` table measured in
    # millions of rows -- around 1.9 seconds per line under production load.
    # A fanout writing ~150 lines spent nearly all of its two-to-eleven
    # minutes writing them, not deciding anything.
    #
    # Nothing is lost by collapsing: record_target_selections! above persists
    # every target's name, reason, affected flag, target label and
    # fingerprints to both the workflow artifact and Step#details, which is
    # the queryable record. The skip lines only ever restated it.
    def log_selections(selections)
      selected, skipped = selections.partition { |_, selection| selection.affected }

      selected.each do |grader, selection|
        log("[grader_fanout] selected #{grader.name} (#{selection.reason}) [#{target_label_for(grader)}] capabilities: #{capabilities_description_for(grader)}")
      end

      return if skipped.empty?

      log("[grader_fanout] skipped #{skipped.size} unaffected target(s): #{skipped.map { |grader, _| grader.name }.sort.join(', ')}")
    end

    # Expands the raw diff's changed files with any :affected_test_analyzer
    # answers before when_files_changed matching. This set is ONLY used for
    # the match decision below — never for record_changed_files!, which must
    # stay a literal diff so its fingerprint stays comparable with the plain
    # `git diff --name-only` fingerprints other landing-validation-cache call
    # sites compute. Strictly additive: a registered analyzer can only turn a
    # would-be skip into a run, never the reverse, so an unregistered,
    # declining, or erroring analyzer leaves matching identical to glob-only
    # behavior against the raw diff.
    def matching_files_for(files)
      return files if files.empty?

      extra = affected_test_files(files)
      extra.empty? ? files : (files + extra).uniq
    end

    def affected_test_files(files)
      context = Syrus::Plugin::Context::WorkspaceContext.new(workspace_path: workspace.path.to_s, changed_files: files)
      Syrus::Plugin::Dispatch.call(:ecosystem, :affected_tests, context).uniq
    end

    # Most recent succeeded grader Step for each name that still belongs to the
    # current checkout. Partial retries can skip a grader for one or more
    # iterations; the next retry should still carry that pass forward. A repair
    # Run that commits a real diff starts a new checkout boundary, so older
    # grader Steps are not reusable for this fanout.
    def reusable_passed_steps_by_name
      return {} if step.loop_id.blank?

      lower_bound = last_code_changing_repair_iteration.to_i
      newest_first(
        workflow.steps
                .where(kind: "grader", loop_id: step.loop_id, state: "succeeded")
                .where("iteration >= ? AND iteration < ?", lower_bound, step.iteration)
      ).each_with_object({}) do |s, memo|
        name = s.details && s.details["name"]
        memo[name] ||= s if name
      end
    end

    def last_code_changing_repair_iteration
      return @last_code_changing_repair_iteration if defined?(@last_code_changing_repair_iteration)

      @last_code_changing_repair_iteration = workflow.steps
              .where(loop_id: step.loop_id)
              .where("iteration <= ?", step.iteration)
              .where.not(kind: %w[grader grader_fanout grader_collect format generate])
              .reorder(nil) # only the max is wanted; see newest_first on sorting whole Step rows
              .includes(:runs)
              .select { |repair_step| repair_step.runs.any? { |repair_run| code_changing_repair_run?(repair_run) } }
              .map(&:iteration)
              .max
    end

    def code_changing_repair_for_this_iteration?
      last_code_changing_repair_iteration == step.iteration
    end

    def code_changing_repair_run?(repair_run)
      repair_run.step_agent_diff.present? || repair_run.head_sha != repair_run.base_sha
    end

    def evidence_driven_landing_repair?
      step.iteration > 1 && code_changing_repair_for_this_iteration? &&
        workflow.work_definition.target_health_narrows_after_code_changing_repair?(workflow)
    end

    # Landing retries retain a successful conclusion when the repair could not
    # have reached the target and its executable inputs are unchanged. A
    # repo-wide target has no declared source scope, so treating every repaired
    # file as one of its inputs recreates the broad fanout this path exists to
    # avoid. For those targets, configuration, command, environment and
    # dependency-closure changes remain invalidating; repositories that need a
    # fresh execution on every repair can opt a grader in with
    # `metadata.always_rerun: true`.
    def partition_evidence_driven_repair_graders(active_graders, passed_steps_by_name)
      repair_files = repair_changed_files
      return [ active_graders, [] ] if repair_files.empty?

      carried_forward = []
      substitutes = []
      remaining = active_graders.reject do |grader|
        prior = passed_steps_by_name[grader.name]
        next false unless prior
        next false if grader.metadata["always_rerun"] == true
        if repair_affects_target?(grader, repair_files)
          focused = focused_substitute_for(grader, repair_files)
          next false unless focused

          substitutes << focused
          carried_forward << [ grader, CarryForwardResult.new("carried forward; repair re-checked by #{focused.name}", target_fingerprints_for(grader), []) ]
          next true
        end

        current = target_fingerprints_for(grader)
        prior_fingerprints = prior.details.to_h["target_fingerprints"].to_h
        next false unless reusable_repair_fingerprints?(grader, prior_fingerprints, current.to_h)

        result = CarryForwardResult.new("carried forward after unaffected repair", current, [])
        carried_forward << [ grader, result ]
        true
      end

      substitutes.uniq(&:name).each { |focused| remaining << focused unless remaining.any? { |grader| grader.name == focused.name } }
      [ remaining, carried_forward ]
    end

    # A whole CI suite that already passed tells the repair round nothing a
    # focused run of the repaired files would not: re-running it after a
    # landing fix took about an hour per round (all rspec shards) to re-prove
    # tests the fix never touched. Its focused counterpart -- same grader type
    # and project, `focused` mode -- checks the repair instead. A failure
    # elsewhere that slips through is what the main grader and main repair
    # exist for. Repairs to suite-wide inputs still re-run the whole suite.
    SUITE_WIDE_REPAIR_INPUTS = %w[
      Gemfile Gemfile.lock package.json package-lock.json .syrus.yml
      spec/rails_helper.rb spec/spec_helper.rb spec/support/ config/ db/schema.rb
      vite.config.ts tsconfig.json
    ].freeze

    def focused_substitute_for(grader, repair_files)
      return nil unless grader.metadata.to_h["grader_mode"] == "ci"
      return nil if repair_files.any? { |file| suite_wide_repair_input?(file) }

      type = grader.metadata.to_h["grader_type"]
      project = grader.metadata.to_h["project_path"]
      all_plan_graders.find do |candidate|
        metadata = candidate.metadata.to_h
        metadata["grader_mode"] == "focused" && metadata["grader_type"] == type && metadata["project_path"] == project
      end
    end

    def suite_wide_repair_input?(file)
      SUITE_WIDE_REPAIR_INPUTS.any? { |input| input.end_with?("/") ? file.start_with?(input) : file == input }
    end

    def all_plan_graders
      @all_plan_graders ||= graph_grade_plan.graders
    end

    # Grader Steps, latest iteration and position first. Each Step carries a
    # large `details` JSON, and ordering whole rows made MySQL filesort rows
    # wide enough to raise `Out of sort memory` -- which failed a merge train's
    # second-round fanout and left it unable to start multisect. Sort only the
    # ids, then load the rows.
    def newest_first(scope)
      ids = scope.reorder(iteration: :desc, position: :desc, id: :desc).pluck(:id)
      rows = Step.where(id: ids).index_by(&:id)
      ids.filter_map { |id| rows[id] }
    end

    def prior_passed_steps_by_name
      newest_first(
        workflow.steps
          .where(kind: "grader", loop_id: step.loop_id, state: "succeeded")
          .where("iteration < ?", step.iteration)
      ).each_with_object({}) do |candidate, memo|
          name = candidate.details.to_h["name"]
          memo[name] ||= candidate if name.present?
        end
    end

    # A changed repair can remove the last file that originally selected a
    # scoped grader. The current base...HEAD target selection must not erase
    # that grader's unresolved conclusion: failed and otherwise inconclusive
    # graders run again even when their source scope no longer matches. Apply
    # this after target-health reuse so an older green record cannot suppress
    # the unresolved result; equivalent CI aliases may still be deduplicated
    # below when their persisted failure identities are the same.
    def force_prior_unsuccessful_graders(active_graders, graders)
      prior_steps = prior_grader_steps_by_name
      forced = graders.select do |grader|
        prior = prior_steps[grader.name]
        prior && !prior.succeeded?
      end

      (active_graders + forced).uniq(&:name)
    end

    # A stacked child's combined tree failed pr_open's post-rebase validation
    # on these graders, and this loop is the repair branch that must clear
    # them (StackBaseValidationRegrade). They run whether or not the child's
    # own changes select them; one this loop already passed in an earlier
    # iteration and carried forward stays carried.
    def force_stack_base_unverified_graders(active_graders, graders, carried_forward)
      names = StackBaseValidationRegrade.grader_names(workflow).to_set
      return active_graders if names.empty?

      carried = carried_forward.map { |grader, _| grader.name }.to_set
      forced = graders.select { |grader| names.include?(grader.name) && !carried.include?(grader.name) }
      @stack_base_forced_grader_names = forced.map(&:name).to_set
      forced.each do |grader|
        next if active_graders.any? { |active| active.name == grader.name }

        log("[grader_fanout] running #{grader.name}: the combined tree #{StackBaseValidationRegrade::REASON} [#{target_label_for(grader)}]")
      end
      (active_graders + forced).uniq(&:name)
    end

    def repair_changed_files
      repair_run = repair_run_for_this_iteration
      DiffReviewVersions::UnifiedDiffFiles.parse(repair_run&.step_agent_diff).filter_map { |entry| entry[:path] }.uniq
    end

    def repair_affects_target?(grader, files)
      target = target_graph.target(target_label_for(grader))
      if target.source_scope.empty?
        return target_graph.dependency_closure_for(target.label).any? do |dependency_label|
          dependency = target_graph.target(dependency_label)
          dependency&.source_scope&.any? && target_graph.affected(dependency.label, changed_files: files).affected
        end
      end

      target_graph.affected(target.label, changed_files: files).affected
    end

    # The input fingerprint hashes the files in the target's and its
    # dependencies' source scopes (the whole repository only when none has
    # one), so it is compared whenever any scope exists. That covers changes
    # the repair's own diff does not show, such as format and generate
    # commits later in the same iteration (formal/SyrusModel/RepairReuse.lean).
    def reusable_repair_fingerprints?(grader, prior, current)
      return false if prior.blank?

      target = target_graph.target(target_label_for(grader))
      keys = %w[command_fingerprint environment_fingerprint]
      keys << "input_fingerprint" if scoped_closure?(target)
      keys.all? { |key| prior[key] == current[key] }
    end

    def scoped_closure?(target)
      return true if target.source_scope.any?

      target_graph.dependency_closure_for(target.label).any? { |label| target_graph.target(label)&.source_scope&.any? }
    end

    def deduplicate_equivalent_failed_variants(graders)
      return [ graders, [] ] unless evidence_driven_landing_repair?

      kept = []
      deduplicated = []
      graders.each do |grader|
        duplicate_of = kept.find { |candidate| equivalent_failed_variant?(candidate, grader) }
        if duplicate_of
          deduplicated << {
            "name" => grader.name,
            "target_label" => target_label_for(grader),
            "canonical_name" => duplicate_of.name,
            "canonical_target_label" => target_label_for(duplicate_of),
            "required" => grader.required,
            "reason" => "equivalent failed identity and unchanged inputs"
          }
        else
          kept << grader
        end
      end
      workflow.set_artifact!(DEDUPLICATED_ARTIFACT_KEY, deduplicated)
      [ kept, deduplicated ]
    end

    def equivalent_failed_variant?(left, right)
      return false unless normalized_grader_name(left.name) == normalized_grader_name(right.name)
      return false unless left.command == right.command
      return false unless equivalent_variant_inputs?(left, right)

      left_failures = prior_failed_identities(left.name)
      right_failures = prior_failed_identities(right.name)
      left_failures.any? && left_failures == right_failures
    end

    def equivalent_variant_inputs?(left, right)
      left_target = target_graph.target(target_label_for(left))
      right_target = target_graph.target(target_label_for(right))
      left_target.source_scope == right_target.source_scope &&
        left_target.dependencies.map(&:to_s).sort == right_target.dependencies.map(&:to_s).sort &&
        left_target.capabilities.to_h == right_target.capabilities.to_h &&
        left_target.owner_config_path == right_target.owner_config_path
    end

    def prior_failed_identities(name)
      prior = prior_grader_steps_by_name[name]
      return [] unless prior&.latest_run

      TestEvidenceLookup.failed_test_cases_for(prior.latest_run, name).filter_map do |test_case|
        test_case["identity"].presence || test_case["name"].presence
      end.sort
    end

    def normalized_grader_name(name)
      name.to_s.downcase.sub(/-ci\z/, "").sub(/\Aci-/, "")
    end

    def record_selection_explanations!(graders, selections, active_graders, carried_forward, deduplicated)
      active_names = active_graders.map(&:name).to_set
      carried_names = carried_forward.map { |grader, _| grader.name }.to_set
      deduplicated_names = deduplicated.map { |entry| entry["name"] }.to_set
      prior_steps = step.iteration > 1 ? prior_grader_steps_by_name : {}
      repair_files = evidence_driven_landing_repair? ? repair_changed_files : []
      selections_by_name = selections.to_h { |grader, selection| [ grader.name, selection ] }

      entries = graders.map do |grader|
        prior = prior_steps[grader.name]
        explanation = if carried_names.include?(grader.name)
          "carried_forward"
        elsif deduplicated_names.include?(grader.name)
          "deduplicated"
        elsif grader.metadata["always_rerun"] == true && active_names.include?(grader.name)
          "explicitly_always_run"
        elsif prior && !prior.succeeded? && active_names.include?(grader.name)
          "prior_failure"
        elsif @stack_base_forced_grader_names&.include?(grader.name) && active_names.include?(grader.name)
          "post_rebase_validation_failure"
        elsif evidence_driven_landing_repair? && active_names.include?(grader.name) && repair_affects_target?(grader, repair_files)
          "repair_affected"
        elsif prior&.succeeded? && active_names.include?(grader.name)
          "fingerprint_changed"
        elsif active_names.include?(grader.name)
          "repair_affected"
        else
          "carried_forward"
        end
        {
          "name" => grader.name,
          "target_label" => target_label_for(grader),
          "explanation" => explanation,
          "selected" => active_names.include?(grader.name),
          "scope_reason" => selections_by_name[grader.name]&.reason
        }.compact
      end
      workflow.set_artifact!(SELECTION_EXPLANATIONS_ARTIFACT_KEY, entries)
      step.update!(details: step.details.to_h.merge(SELECTION_EXPLANATIONS_ARTIFACT_KEY => entries))
    end

    def prior_grader_steps_by_name
      @prior_grader_steps_by_name ||= workflow.steps
        .where(kind: "grader", loop_id: step.loop_id)
        .where("iteration < ?", step.iteration)
        .reorder(iteration: :desc, position: :desc)
        .each_with_object({}) do |candidate, memo|
          name = candidate.details.to_h["name"]
          memo[name] ||= candidate if name.present?
        end
    end

    def partition_rerun_only_failed_graders(active_graders, passed_steps_by_name)
      carried_forward = []
      remaining = active_graders.reject do |grader|
        next false unless passed_steps_by_name.key?(grader.name)

        result = target_health_reuse.for_target(target_label_for(grader))
        if grader.required && result.reusable?
          carried_forward << [ grader, result ]
          true
        else
          forced = forced_target_health_entry(grader, result, reason: carry_forward_blocked_reason(grader, result)).merge(
            "source_iteration" => passed_steps_by_name[grader.name]&.iteration || step.iteration - 1,
            "carry_forward_blocked" => true
          )
          record_target_health_forced!([ forced ])
          false
        end
      end

      [ remaining, carried_forward ]
    end

    # An infrastructure-only iteration has no repair step, and a no-change
    # repair iteration had one but it committed nothing -- either way the
    # checkout and target inputs are unchanged. Preserve successful sibling
    # results and rerun only checks whose outcome was inconclusive. This is
    # unconditional: `grade.rerun_only_failed` controls retries after code
    # repair, not whether an untouched checkout should relaunch every
    # already-successful grader again.
    def partition_transient_retry_graders(active_graders, passed_steps_by_name, reason:)
      carried_forward = []
      remaining = active_graders.reject do |grader|
        prior = passed_steps_by_name[grader.name]
        next false unless prior && grader.required

        fingerprints = target_fingerprints_for(grader)
        next false unless prior.details.to_h["target_fingerprints"] == fingerprints.to_h.deep_stringify_keys

        result = CarryForwardResult.new(reason, fingerprints, [])
        carried_forward << [ grader, result ]
        true
      end

      [ remaining, carried_forward ]
    end

    def retrying_transient_only_failure?
      return @retrying_transient_only_failure if defined?(@retrying_transient_only_failure)
      return @retrying_transient_only_failure = false if step.loop_id.blank? || step.iteration <= 1

      # Pick the id, then load the row: steps.details holds grader output, and
      # sorting whole rows under the association's ORDER BY ran MySQL out of
      # sort memory.
      prior_collect_id = workflow.steps.where(
        kind: "grader_collect",
        loop_id: step.loop_id,
        iteration: step.iteration - 1
      ).pick(:id)
      prior_collect = prior_collect_id && Step.find_by(id: prior_collect_id)
      @retrying_transient_only_failure =
        prior_collect&.details.to_h[Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY] == true
    end

    # The repair step for this exact iteration (landing_fix, implement,
    # respond, analyze_and_fix, ...) shares this fanout Step's own iteration
    # number -- StepDispatcher#enqueue_next_loop_iteration! stamps repair and
    # check steps together as `next_iteration`. When that repair Run
    # committed no diff at all (Steps::Base#no_changes_confirmed_not_broken?
    # let the step succeed anyway -- e.g. because report_main_concern was
    # filed for a diagnosed failure), the checkout is provably unchanged
    # from what the previous iteration's graders already ran against, so a
    # previously-passing required grader cannot have a different outcome
    # this time. Only the grader(s) that actually failed need to run again.
    def retrying_no_change_repair?
      return @retrying_no_change_repair if defined?(@retrying_no_change_repair)
      return @retrying_no_change_repair = false if step.loop_id.blank? || step.iteration <= 1

      repair_run = repair_run_for_this_iteration
      @retrying_no_change_repair = repair_run.present? && !code_changing_repair_run?(repair_run)
    end

    def repair_run_for_this_iteration
      repair_step = workflow.steps
        .where(loop_id: step.loop_id, iteration: step.iteration)
        .where.not(kind: %w[grader grader_fanout grader_collect format generate])
        .first
      return nil unless repair_step

      repair_step.runs.order(:created_at).last
    end

    def carry_forward_blocked_reason(grader, result)
      return result.reason if grader.required

      "target is optional; only required targets are eligible for carry-forward"
    end

    # Snapshots enough of the prior passing grader Step's details for
    # Steps::GraderCollect to both report it in this iteration's results and
    # record a per-iteration GraderConclusion for it, without re-querying
    # Steps itself.
    def record_carried_forward_graders!(carried_forward, passed_steps_by_name)
      entries = carried_forward.map do |grader, result|
        prior_details = passed_steps_by_name[grader.name]&.details || {}
        {
          "name" => grader.name,
          "required" => grader.required,
          "target_label" => target_label_for(grader),
          "ci_checks" => ci_checks_for(grader),
          "source_iteration" => passed_steps_by_name[grader.name]&.iteration || step.iteration - 1,
          "reason" => result.reason,
          "target_fingerprints" => result.fingerprints.to_h,
          "target_health_record_refs" => result.record_refs,
          "exit_code" => prior_details["exit_code"],
          "duration_s" => prior_details["duration_s"],
          "log_path" => prior_details["log_path"],
          "log_bytes" => prior_details["log_bytes"],
          "output" => prior_details["output"]
        }.compact
      end
      workflow.set_artifact!(CARRIED_FORWARD_ARTIFACT_KEY, entries)
    end

    # After an agentic rebase during landing, re-run only the graders whose
    # scope covers a file the agent's resolution touched and carry every other
    # grader's passing landing result forward. Gated like the clean-rebase
    # carry-forward (Repository#trust_clean_rebase_grade); everything that
    # cannot be proven falls back to running the grader.
    def carry_forward_after_agentic_rebase(active_graders, grader_fingerprint)
      unchanged = [ active_graders, [] ]
      return unchanged unless agentic_rebase_carry_forward_applicable?

      record = LandingAgenticRebase.recorded_for(workflow: workflow, job: job, head_sha: current_head_sha)
      return unchanged unless record

      source = LandingValidationCache.carry_forward_source_for(
        job: job,
        base_ref: record["base_ref"],
        base_sha: record["base_sha"],
        grader_fingerprint: grader_fingerprint,
        changed_files_fingerprint: nil,
        allow_base_move: true
      )
      unless source.reusable?
        log("[grader_fanout] agentic rebase: not carrying graders forward - #{source.reason}")
        return unchanged
      end

      base_changed = base_changed_files_since(source.artifact["base_sha"], record["base_sha"])
      if base_changed.nil?
        log("[grader_fanout] agentic rebase: not carrying graders forward - could not list what the base changed between #{source.artifact["base_sha"].to_s.first(9)} and #{record["base_sha"].to_s.first(9)}")
        return unchanged
      end
      if base_changed.any? && workflow.trigger_kind == "merge_train"
        log("[grader_fanout] agentic rebase: not carrying graders forward - the base moved under a merge train, which lands only a tree it graded")
        return unchanged
      end

      manifest = source.workflow&.artifact(LandingValidationManifest::ARTIFACT_KEY)
      unless manifest.is_a?(Hash) && manifest["head_sha"].to_s == record["pre_head_sha"].to_s
        log("[grader_fanout] agentic rebase: not carrying graders forward - the prior validation manifest is not for the pre-rebase head")
        return unchanged
      end

      # The prior grade covered the old base. Every file the base itself
      # changed since then reaches the rebased tree just as surely as a file
      # the agent touched, so a grader whose scope it reaches runs again.
      touched = (Array(record["touched_files"]) + base_changed).uniq.sort
      partition = LandingAgenticRebase.partition(
        graders: active_graders,
        touched_files: touched,
        manifest: manifest,
        target_graph: target_graph,
        label_for: method(:target_label_for),
        fingerprints_for: method(:target_fingerprints_for)
      )

      carried = partition.carried.map do |grader, reason|
        log("[grader_fanout] carrying #{grader.name} forward after agentic rebase (#{reason}) [#{target_label_for(grader)}]")
        [ grader, CarryForwardResult.new(reason, target_fingerprints_for(grader), []) ]
      end
      partition.rerun.each do |grader, reason|
        log("[grader_fanout] re-running #{grader.name} after agentic rebase (#{reason}) [#{target_label_for(grader)}]")
      end
      return unchanged if carried.empty?

      record_agentic_rebase_carry_forward!(carried, partition.rerun, touched, source, manifest)
      carried_names = carried.map { |grader, _| grader.name }.to_set
      [ active_graders.reject { |grader| carried_names.include?(grader.name) }, carried ]
    end

    # Files the base branch changed between the base the prior validation was
    # graded on and the base the rebase landed on. nil when that cannot be
    # shown (a base missing from either side, or a commit this checkout does
    # not have), which callers treat as "carry nothing".
    def base_changed_files_since(old_base_sha, new_base_sha)
      return nil if old_base_sha.blank? || new_base_sha.blank?
      return [] if old_base_sha == new_base_sha

      GitRunner.new.run("diff", "--name-only", "--no-renames", old_base_sha, new_base_sha, chdir: workspace.path.to_s)
        .split("\n").map(&:strip).reject(&:empty?).uniq
    rescue GitRunner::GitError
      nil
    end

    def agentic_rebase_carry_forward_applicable?
      repository.trust_clean_rebase_grade? &&
        LandingGraderPlan::LANDING_TRIGGER_KINDS.include?(workflow.trigger_kind) &&
        !workflow.work_definition.landing_validation_child? &&
        grader_fanout_reuse_enabled? &&
        step.iteration.to_i <= 1
    end

    def record_agentic_rebase_carry_forward!(carried, rerun, touched, source, manifest)
      by_label = Array(manifest["targets"]).index_by { |target| target["target_label"] }
      entries = carried.map do |grader, result|
        label = target_label_for(grader)
        {
          "name" => grader.name,
          "required" => grader.required,
          "target_label" => label,
          "ci_checks" => ci_checks_for(grader),
          "source_iteration" => 1,
          "reason" => result.reason,
          "source" => "agentic_rebase_carry_forward",
          "source_workflow_id" => source.workflow&.id,
          "source_head_sha" => manifest["head_sha"],
          "target_fingerprints" => result.fingerprints.to_h,
          "target_health_record_refs" => [],
          "exit_code" => by_label.dig(label, "exit_code")
        }.compact
      end
      workflow.set_artifact!(CARRIED_FORWARD_ARTIFACT_KEY, entries)
      workflow.set_artifact!(
        LandingAgenticRebase::DECISIONS_ARTIFACT_KEY,
        {
          "touched_files" => touched,
          "carried" => entries.map { |entry| entry.slice("name", "target_label", "reason") },
          "rerun" => rerun.map { |grader, reason| { "name" => grader.name, "target_label" => target_label_for(grader), "reason" => reason } }
        }
      )
    end

    def enforce_required_target_health_for_unaffected_graders(active_graders, selections)
      skipped = []
      forced = selections.filter_map do |grader, selection|
        next if selection.affected || !grader.required

        result = target_health_reuse.for_target(target_label_for(grader))
        if result.reusable?
          skipped << skipped_target_health_entry(grader, result)
          next
        end

        forced_entry = forced_target_health_entry(grader, result)
        record_target_health_forced!([ forced_entry ])
        grader
      end

      record_target_health_skips!(skipped) if skipped.any?
      (active_graders + forced).uniq(&:name)
    end

    def skip_reusable_target_health!(graders)
      skipped = []
      forced = []
      remaining = graders.reject do |grader|
        next false unless grader.required

        result = target_health_reuse.for_target(target_label_for(grader))
        if result.reusable?
          skipped << skipped_target_health_entry(grader, result)
          true
        else
          forced << forced_target_health_entry(grader, result)
          log("[grader_fanout] target health miss for #{grader.name}: #{result.reason} [#{target_label_for(grader)}]")
          false
        end
      end

      record_target_health_skips!(skipped) if skipped.any?
      record_target_health_forced!(forced) if forced.any?
      remaining
    end

    def forced_target_health_entry(grader, result, reason: result.reason)
      {
        "name" => grader.name,
        "required" => grader.required,
        "target_label" => target_label_for(grader),
        "ci_checks" => ci_checks_for(grader),
        "reason" => reason,
        "target_fingerprints" => result.fingerprints.to_h,
        "target_health_record_refs" => result.record_refs
      }
    end

    def skipped_target_health_entry(grader, result)
      ref = result.record_refs.first || {}
      {
        "name" => grader.name,
        "required" => grader.required,
        "target_label" => target_label_for(grader),
        "ci_checks" => ci_checks_for(grader),
        "reason" => result.reason,
        "target_fingerprints" => result.fingerprints.to_h,
        "target_health_record_refs" => result.record_refs
      }.merge(ref.slice("target_health_record_id", "commit_sha", "checked_at")).compact
    end

    def record_target_health_skips!(entries)
      entries.each do |entry|
        commit = entry["commit_sha"].to_s.first(7).presence || "unknown commit"
        log("[grader_fanout] skipped #{entry['name']} (#{entry['reason']} from #{commit}) [#{entry['target_label']}]")
      end
      combined = append_artifact_entries(TARGET_HEALTH_SKIPS_ARTIFACT_KEY, entries)
      step.update!(details: step.details.to_h.merge(TARGET_HEALTH_SKIPS_ARTIFACT_KEY => step_detail_entries(combined)))
    end

    def record_target_health_forced!(entries)
      entries.each do |entry|
        log("[grader_fanout] forced validation for #{entry['name']} (#{entry['reason']}) [#{entry['target_label']}]")
      end
      combined = append_artifact_entries(TARGET_HEALTH_FORCED_ARTIFACT_KEY, entries)
      step.update!(details: step.details.to_h.merge(TARGET_HEALTH_FORCED_ARTIFACT_KEY => step_detail_entries(combined)))
    end

    # The full entries live in the workflow artifact, which is what every
    # server-side reader uses. The Step's details copy only feeds the job
    # page's summary, so it drops the per-target fingerprints: repeated for
    # every grader, they made a fan-out Step row of
    # a large repository exceed 256KB, and MySQL then refused any query that
    # sorted full step rows ("Out of sort memory") -- the job page, bulk job
    # actions and restarting the grade loop all failed with a 500.
    STEP_DETAIL_OMITTED_ENTRY_KEYS = %w[target_fingerprints].freeze

    def step_detail_entries(entries)
      Array(entries).map { |entry| entry.to_h.stringify_keys.except(*STEP_DETAIL_OMITTED_ENTRY_KEYS) }
    end

    def append_artifact_entries(key, entries)
      combined = (Array(workflow.artifact(key)) + entries).uniq do |entry|
        [ entry["name"], entry["target_label"], entry["reason"] ]
      end
      workflow.set_artifact!(key, combined)
      combined
    end

    def record_plan_source!(plan, grader_fingerprint)
      workflow.set_artifact!("grade_plan_source", plan.source)
      workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, grader_fingerprint)
      workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, current_head_sha)
      workflow.set_artifact!(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY, current_base_sha)
    end

    def current_base_sha
      GitRunner.new.run("rev-parse", default_branch_ref, chdir: workspace.path.to_s).strip
    rescue StandardError => e
      log("[grader_fanout] could not read current base for landing validation: #{e.message}")
      nil
    end

    def record_changed_files!(files)
      normalized = Array(files).map(&:to_s).sort
      workflow.set_artifact!("grade_plan_changed_files", normalized)
      workflow.set_artifact!("grade_plan_changed_files_fingerprint", LandingValidationCache.changed_files_fingerprint(normalized))
    end

    def clear_changed_files!
      workflow.set_artifact!("grade_plan_changed_files", nil)
      workflow.set_artifact!("grade_plan_changed_files_fingerprint", nil)
    end

    def record_implementation_capability_escalation!(matching_files)
      result = ImplementationCapabilityEscalation.call(
        workflow: workflow,
        graph: target_graph,
        changed_files: matching_files
      )
      return unless result.escalated?
      return if implementation_capability_escalation_recorded?(result)

      WorkflowWarnings.record!(
        workflow: workflow,
        step: step,
        kind: ImplementationCapabilityEscalation::KIND,
        severity: "high",
        title: result.warning_title,
        evidence: result.evidence,
        suggested_prompt: result.suggested_prompt
      )
      target_label = result.most_constrained_target.fetch("target_label")
      log("[grader_fanout] warning: implementation capability escalation detected for #{target_label}")
    end

    def implementation_capability_escalation_recorded?(result)
      target_label = result.most_constrained_target.fetch("target_label")
      workflow.workflow_warnings.where(kind: ImplementationCapabilityEscalation::KIND).any? do |warning|
        warning.evidence.to_h.dig("most_constrained_target", "target_label") == target_label
      end
    end

    def reusable_success(grader_fingerprint, active_graders)
      head_sha = current_head_sha
      return nil if head_sha.blank?

      GraderConclusionCache.latest_success(
        repository: repository,
        commit_sha: head_sha,
        grader_fingerprint: grader_fingerprint,
        required_grader_names: active_graders.map(&:name)
      )
    end

    def current_head_sha
      GitRunner.new.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip
    rescue StandardError => e
      log("[grader_fanout] could not read current HEAD for grader conclusion cache: #{e.message}")
      nil
    end

    def apply_loop_max_iterations!(max_iterations)
      loop_node = Array(workflow.chain_template).find { |node| loop_node_for_current_step?(node) }
      return unless loop_node

      workflow.extend_chain! do |template|
        template.find { |node| loop_node_for_current_step?(node) }["max_iterations"] = max_iterations
      end
    end

    def loop_node_for_current_step?(node)
      case node["type"]
      when "loop"
        Array(node["steps"]).map(&:to_s).include?(step.kind)
      when "retry_until"
        (Array(node["repair"]).map(&:to_s) + Array(node["check"]).map(&:to_s)).include?(step.kind)
      else
        false
      end
    end

    # Insert one Step per grader between this fanout Step and its
    # current next_step (which is the iteration's grader_collect).
    # Bump positions of everything past the insertion point to
    # make room.
    def materialize_grader_steps!(graders)
      continuation = step.next_step
      insertion_position = step.position + 1
      offset = graders.size
      source_snapshot = nil
      materialized = false

      return false unless continue_side_effects?("[grader_fanout] materialization")

      source_snapshot = current_source_snapshot_for_projection
      publish_source_snapshot!(source_snapshot) if source_snapshot

      with_materialization_lock_retries do
        heartbeat!
        Step.transaction do
          unless continue_side_effects?("[grader_fanout] materialization")
            source_snapshot = nil
            next
          end

          workflow.steps.where("position >= ?", insertion_position).update_all(
            [ "position = position + ?", offset ]
          )
          heartbeat!

          new_steps = graders.each_with_index.map do |grader, index|
            heartbeat! if (index % 5).zero?
            prepare_targets = prepare_targets_for(grader)
            target_fingerprints = target_fingerprints_for(grader)

            Step.create!(
              workflow: workflow,
              kind: "grader",
              position: insertion_position + index,
              iteration: step.iteration,
              loop_id: step.loop_id,
              placement_policy: grader_placement_policy,
              details: grader_details(grader, prepare_targets: prepare_targets, target_fingerprints: target_fingerprints)
                .merge(distributed_grader_details(grader, source_snapshot: source_snapshot, target_fingerprints: target_fingerprints))
                .merge("fanout_grader_count" => graders.size)
            )
          end

          link_materialized_grader_steps!(new_steps, continuation)

          # workflow-engine-v3 A5: the graders all run from this fanout, and the
          # continuation waits for every one of them. Stating the fan-in as edges
          # is what lets "find next" be a ready-set query instead of a sentinel
          # plus a per-kind waits_for_terminal_step_kind rule.
          new_steps.each { |grader| grader.update!(depends_on_ids: [ step.id ]) }
          continuation&.update!(depends_on_ids: new_steps.map(&:id))
          materialized = true
        end
      end

      materialized
    end

    def publish_materialized_source_snapshot!
      snapshot_id = materialized_grader_steps.find_each.lazy
        .map { |grader_step| grader_step.details.to_h["source_snapshot_id"] }
        .find(&:present?)
      return if snapshot_id.blank?

      publish_source_snapshot!(workflow.source_snapshots.find(snapshot_id))
    end

    def publish_source_snapshot!(source_snapshot)
      return unless continue_side_effects?("[grader_fanout] source snapshot publication")

      heartbeat!
      publish_prepared_workspace_archive!(source_snapshot)
      heartbeat!
      publish_source_snapshot_ref!(source_snapshot.source_sha, source_snapshot.source_ref)
      heartbeat!
    end

    def with_materialization_lock_retries
      attempts = 0

      begin
        yield
      rescue *MATERIALIZATION_LOCK_ERRORS => e
        attempts += 1
        raise if attempts > MATERIALIZATION_LOCK_RETRY_ATTEMPTS

        log("[grader_fanout] transient step materialization lock conflict (#{e.class}); retrying #{attempts}/#{MATERIALIZATION_LOCK_RETRY_ATTEMPTS}")
        sleep(0.05 * attempts) unless Rails.env.test?
        retry
      end
    end

    def link_materialized_grader_steps!(new_steps, continuation)
      if distributed_parallel_grader_projection_enabled?
        step.update!(next_step_id: new_steps.first&.id || continuation&.id)
        new_steps.each { |grader| grader.update!(next_step_id: continuation&.id) }
      else
        # Gate-off workflows preserve the legacy linked-list shape: graders run
        # one after another, then the original continuation collects them.
        ([ step ] + new_steps).each_cons(2) { |a, b| a.update!(next_step_id: b.id) }
        new_steps.last.update!(next_step_id: continuation&.id)
      end
    end

    def grader_details(grader, prepare_targets:, target_fingerprints:)
      {
        "name" => grader.name,
        "display_name" => grader.display_name,
        "target_label" => target_label_for(grader),
        "command" => grader.command,
        "phase" => grader.metadata["phase"],
        "configured_phases" => grader.metadata["configured_phases"],
        "legacy_ci_command" => grader.metadata["legacy_ci_command"],
        "legacy_source_grader" => grader.metadata["legacy_source_grader"],
        "grader_type" => grader.metadata["grader_type"],
        "grader_framework" => grader.metadata["grader_framework"],
        "grader_mode" => grader.metadata["grader_mode"],
        "technically_overridable" => grader.metadata["technically_overridable"] == true,
        # The phases in which this grader's failure stops its round's other
        # graders (GraderFailFast), from `fail_fast:` in .syrus.yml.
        GraderFailFast::PHASES_KEY => grader.metadata[GraderFailFast::PHASES_KEY],
        "ci_checks" => ci_checks_for(grader),
        "project_path" => grader.metadata["project_path"],
        "coverage_outputs" => grader.metadata["coverage_outputs"],
        "result_outputs" => grader.metadata["result_outputs"],
        "artifact_outputs" => grader.metadata["artifact_outputs"],
        "filter_capabilities" => grader.metadata["filter_capabilities"],
        # Where grader input materializers write runtime profiles. Steps::Grader
        # reads them from these details; without them the profiles were never
        # written and parallel runtime grouping silently fell back to file size.
        "runtime_profile_destination" => grader.metadata["runtime_profile_destination"],
        "shard_runtime_profile_destination" => grader.metadata["shard_runtime_profile_destination"],
        "shard_runtime_profile_key" => grader.metadata["shard_runtime_profile_key"],
        "capabilities" => target_capabilities_for(grader),
        "required_capabilities" => target_capabilities_for(grader),
        "resources" => grader.resources&.to_h,
        "description" => grader.description,
        "required" => grader.required,
        "timeout_minutes" => grader.timeout_minutes,
        "when_files_changed" => grader.when_files_changed,
        "prepare_targets" => prepare_targets,
        "prepare_commands" => prepare_targets.flat_map { |target| target["commands"] },
        "junit_output" => grader.junit_output,
        "failures" => grader.failures,
        "base_retry" => base_retry_details(grader.base_retry),
        "target_fingerprints" => target_fingerprints.to_h
      }
    end

    def base_retry_details(base_retry)
      return nil unless base_retry
      return base_retry if base_retry.is_a?(Hash)

      base_retry.to_h.stringify_keys
    end

    def distributed_grader_details(grader, source_snapshot:, target_fingerprints:)
      return {} unless distributed_grader_projection_enabled?

      target_label = target_label_for(grader)

      {
        "projected_target_label" => target_label,
        "projected_target_fingerprint" => target_fingerprints.command_fingerprint,
        "projected_resource_key" => "target:#{target_label}",
        "barrier_group" => grader_barrier_group,
        "barrier_labels" => [ "grader_collect" ],
        "source_snapshot_id" => source_snapshot.id,
        "source_snapshot" => {
          "id" => source_snapshot.id,
          "source_sha" => source_snapshot.source_sha,
          "source_ref" => source_snapshot.source_ref,
          "tree_sha" => source_snapshot.tree_sha,
          "fingerprint" => source_snapshot.fingerprint
        }.compact
      }
    end

    def current_source_snapshot_for_projection
      return nil unless distributed_grader_projection_enabled?

      source_sha = current_head_sha.presence
      tree_sha = current_tree_sha.presence
      unless source_sha && tree_sha
        raise WorkflowSourceSnapshots::InfrastructureStateError, "workflow source snapshot metadata missing: current checkout identity"
      end
      source_ref = current_source_ref(source_sha)

      current = WorkflowSourceSnapshots.current_for(workflow)
      if current&.source_sha == source_sha && current&.tree_sha == tree_sha && current&.source_ref == source_ref
        log("[grader_fanout] verified existing source snapshot ##{current.id} for #{source_sha.first(7)}")
        return current
      end

      snapshot = WorkflowSourceSnapshots.record!(
        workflow: workflow,
        creator_step: step,
        source_sha: source_sha,
        source_ref: source_ref,
        tree_sha: tree_sha
      )
      log("[grader_fanout] recorded source snapshot ##{snapshot.id} #{source_ref}@#{source_sha.first(7)}")
      snapshot
    end

    def publish_prepared_workspace_archive!(source_snapshot)
      plan = RepoPrepPlan.for(workspace.path)
      unless prepared_workspace_matches_current_plan?(plan)
        log("[grader_fanout] prepared workspace archive skipped; prepare output does not match current plan")
        return false
      end

      with_run_heartbeat do
        PreparedWorkspaceArchive.publish!(
          workflow: workflow,
          snapshot: source_snapshot,
          step: step,
          path: workspace.path,
          plan: plan,
          log: ->(message, **_kwargs) { log(message) }
        )
      end
    end

    def prepared_workspace_matches_current_plan?(plan)
      fresh_workflow = workflow.reload
      prepared = fresh_workflow.artifact("prepared_workspace").to_h
      return false if fresh_workflow.artifact("prepare_failure").present?
      return false unless PreparedWorkspaceState.new(workspace.path).prepared_for?(plan.commands)

      prepared["prepare_fingerprint"] == PreparedWorkspaceArchive.prepare_fingerprint_for(plan, path: workspace.path)
    end

    def current_tree_sha
      return @current_tree_sha if defined?(@current_tree_sha)

      @current_tree_sha = GitRunner.new.run("rev-parse", "HEAD^{tree}", chdir: workspace.path.to_s).strip
    rescue StandardError => e
      log("[grader_fanout] could not read current tree for source snapshot metadata: #{e.message}")
      @current_tree_sha = nil
    end

    def current_source_ref(_source_sha)
      "refs/syrus/source-snapshots/runs/#{run.id}"
    end

    def publish_source_snapshot_ref!(source_sha, remote_ref)
      log("[grader_fanout] publishing source snapshot #{source_sha.first(7)} to #{remote_ref}")
      WorkflowSourceSnapshots::RefPublisher.publish!(
        run: run,
        workspace: workspace,
        source_sha: source_sha,
        remote_ref: remote_ref,
        log: method(:log)
      )
      log("[grader_fanout] published source snapshot #{source_sha.first(7)} to #{remote_ref}")
      remote_ref
    end

    def grader_barrier_group
      [ "workflow", workflow.id, "loop", step.loop_id.presence || "none", "iteration", step.iteration, "grader_collect" ].join(":")
    end

    def distributed_grader_projection_enabled?
      Feature.distributed_workflow_dag_enabled?(repository)
    end

    def distributed_parallel_grader_projection_enabled?
      distributed_grader_projection_enabled?
    end

    def grader_placement_policy
      return Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE unless distributed_grader_projection_enabled?

      Step::Kind.fetch("grader").placement_policy_for(repository)
    end

    def materialized_grader_steps
      workflow.steps
        .where(kind: "grader", iteration: step.iteration, loop_id: step.loop_id)
        .where("position > ?", step.position)
    end

    def effective_plan(plan)
      LandingGraderPlan.effective(
        plan,
        trigger_kind: workflow.trigger_kind,
        iteration: run.iteration,
        phase: health_grader_phase,
        repository: repository,
        job: job
      )
    end

    def graph_grade_plan
      TargetGraph::GradePlan.for(workspace_path: workspace.path, graph: target_graph)
    rescue SyrusYml::ParseError => e
      raise StepFailed, ".syrus.yml grade config is invalid: #{e.message}"
    end

    # One entry per transitive `kind: prepare` dependency target, in
    # dependency order -- Steps::Grader (via PrepareTargetExecution) runs
    # each of these at most once per workflow workspace before the grader
    # command itself.
    def prepare_targets_for(grader)
      target_graph.prepare_dependencies_for(target_label_for(grader)).map do |target|
        project_path = target_graph.project(target.project_id)&.path.to_s
        {
          "target_label" => target.label.to_s,
          "commands" => Array(target.metadata.fetch("commands") { [ target.command ] }).flatten.map(&:to_s)
        }.tap do |payload|
          payload["project_path"] = project_path if project_path.present?
        end
      end
    end

    def target_fingerprints_for(grader)
      label = target_label_for(grader)
      @target_fingerprints_by_label ||= {}
      @target_fingerprints_by_label[label] ||= TargetGraph::Fingerprints.for_target(
        workspace_path: workspace.path,
        graph: target_graph,
        label: label,
        file_digests: target_file_digests
      )
    end

    # One set of file digests for every fingerprint this fan-out computes: the
    # CI-phase parity manifest fingerprints every target in the plan, and the
    # target-health checks fingerprint the selected ones again. Hashing the
    # tree once per target took three to four minutes of each fan-out in
    # production. The workspace does not change during the fan-out -- the
    # per-label memo above already relies on that.
    def target_file_digests
      @target_file_digests ||= TargetGraph::FileDigests.new(workspace.path)
    end

    def target_health_reuse
      @target_health_reuse ||= TargetHealthReuse.new(
        repository: repository,
        graph: target_graph,
        workspace_path: workspace.path,
        file_digests: target_file_digests
      )
    end

    def grader_fanout_reuse_enabled?
      workflow.work_definition.grader_fanout_reuse_enabled?(workflow)
    end

    def enforce_required_target_health_for_unaffected_graders?
      grader_fanout_reuse_enabled? &&
        workflow.work_definition.enforce_required_target_health_for_unaffected_graders?(workflow)
    end

    # A code-changing repair normally stands this down: the repair is exactly
    # what invalidates the previous iteration's passes. That is a coarse
    # proxy, though, and skip_reusable_target_health! asks the precise
    # question instead -- fingerprints recomputed from the post-repair
    # workspace, dependency closure included -- so a definition may opt into
    # trusting it (WorkDefinitions::Base#target_health_narrows_after_code_changing_repair?).
    def target_health_narrowing_applies?
      return false unless grader_fanout_reuse_enabled?
      return true unless code_changing_repair_for_this_iteration?

      workflow.work_definition.target_health_narrows_after_code_changing_repair?(workflow)
    end

    def target_label_for(grader)
      grader.metadata["target_label"].presence || "//:grade/#{grader.name}"
    end

    def ci_checks_for(grader)
      grader.metadata["ci_checks"] || grader.metadata["ci_check_names"] || grader.metadata["github_checks"]
    end

    def target_capabilities_for(grader)
      target_graph.target(target_label_for(grader)).capabilities.to_h
    end

    def capabilities_description_for(grader)
      capabilities = target_capabilities_for(grader)
      return "default linux" if capabilities.blank?

      capabilities.map { |dimension, values| "#{dimension}=#{Array(values).join('/')}" }.join(", ")
    end

    def target_graph
      return @target_graph if defined?(@target_graph)

      @target_graph = TargetGraph::Compiler.compile(workspace.path)
    end

    def review_grader_context?
      grader_phase == :review
    end

    def grader_phase
      health_grader_phase || LandingGraderPlan.phase_for(
        trigger_kind: workflow.trigger_kind,
        iteration: run.iteration,
        repository: repository,
        job: job
      )
    end

    def health_grader_phase
      return unless workflow.trigger_kind == "main_grader"

      branch = workflow.artifact("health_branch").presence || repository.default_branch
      DeliveryPolicy.for(repository: repository).branch_health_grade_phase(branch).to_sym
    end
  end
end
