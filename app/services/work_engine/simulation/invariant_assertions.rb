# frozen_string_literal: true

module WorkEngine
  module Simulation
    # Asserts the invariant monitor's invariants (Invariants.registry) on the
    # simulated world after every tick, scoped to the scenario's Jobs.
    #
    # Production thresholds are wall-clock ("stranded for 2 hours"), but a
    # simulated tick takes milliseconds of real time, so a wall-clock
    # threshold would never elapse inside a scenario. The simulator therefore
    # evaluates every invariant with its duration thresholds at zero -- the
    # condition alone counts -- and replaces the threshold with persistence:
    # a violation fails the scenario once the same fingerprint has been
    # reported on `sustain` consecutive ticks. A tick is one reconciler pass,
    # so "held for N ticks" means "N reconciler passes saw it and none
    # repaired it", which is what the production threshold approximates.
    #
    # When the scenario ends quiescent (waiting on an external actor, or
    # stuck because nothing changed), the world can no longer move on its
    # own, so every violation still present counts regardless of how long it
    # has been seen.
    #
    # The retry-storm window is a count over a window rather than an age, and
    # the default hour of real time already spans a whole scenario; it keeps
    # its production value. So does its outage horizon: zeroed, every outage
    # failure would read as one outlasting it.
    #
    # Scenario YAML can tune this under `invariants:`:
    #
    #   invariants:
    #     only: [zombie_workflows]          # default: every invariant
    #     except: [failed_blockers]
    #     sustain: { landing_progress: 20 } # ticks
    #     options: { retry_storms: { max_failures: 8 } }
    #     expected:                         # violations this scenario models
    #       - invariant: failed_blockers
    #         job: root                     # optional fixture key
    #         discriminator: zombie_workflow # optional prefix
    #         required: true                # fail if it never appears
    #         reason: why this is the point of the scenario
    #
    # Beside the registry, the simulator asserts structural guarantees that
    # have no production monitor because a violation is already the outcome
    # it prevents (UNGRADED_TRAIN_LANDING and UNGRADED_SOLO_LANDING below).
    # They always run and fail on the first tick they are seen.
    class InvariantAssertions
      # A merge train that rebased onto a moved base lands a tree no earlier
      # grade saw. Landing it is only sound once a grade loop after that
      # rebase passed; a carried or skipped grade is a validation of a
      # different tree. The one exception is a repository whose operator
      # trusts clean rebases (Repository#trust_clean_rebase_grade): there the
      # clean rebase may carry the grade onto the moved base.
      UNGRADED_TRAIN_LANDING = "graded_train_landing"
      TRAIN_LAND_KINDS = %w[merge_train_land merge_train_land_after_rebase].freeze
      # The same guarantee for a solo landing (auto_merge, external_pr_merge):
      # a merge step whose final clean rebase moved the base merges only once
      # a grade loop after that rebase passed. The rebase and the merge can be
      # the same step; then it may merge only when the rebase kept the graded
      # base (same commit or same tree), or when a repository that trusts
      # clean rebases carried the grade onto the moved base.
      UNGRADED_SOLO_LANDING = "graded_solo_landing"
      SOLO_MERGE_KINDS = %w[auto_merge external_pr_merge].freeze
      LANDING_TRIGGER_KINDS = %w[merge_train auto_merge external_pr_merge].freeze
      DEFAULT_SUSTAIN_TICKS = {
        "landing_progress" => 10,
        "approval_backing" => 1,
        "slot_holders" => 3,
        "retry_storms" => 1,
        "failed_blockers" => 5,
        "abandoned_blockers" => 5,
        "zombie_workflows" => 5,
        "wait_cycles" => 3,
        "paused_rebase_holds" => 3
      }.freeze
      # Options that keep their production value in simulation (see above).
      KEEP_DURATION_OPTIONS = { "retry_storms" => %i[window outage_horizon] }.freeze
      FALLBACK_SUSTAIN_TICKS = 5

      Expected = Data.define(:invariant, :job_id, :discriminator, :required, :reason) do
        def matches?(violation)
          return false unless violation.invariant == invariant
          return false if discriminator.present? && !violation_conditions(violation).any? { |value| value.to_s.start_with?(discriminator) }
          return true if job_id.nil?

          job_ids = Array(violation.affected_ids["job_ids"]).map(&:to_i)
          job_ids << violation.subject_id.to_i if violation.subject_type == "Job"
          job_ids.include?(job_id.to_i)
        end

        def label = [ invariant, job_id && "job #{job_id}", discriminator ].compact.join(" ")

        private

        def violation_conditions(violation)
          [ violation.discriminator, violation.details["condition"], violation.details["reason"] ].compact
        end
      end

      Streak = Struct.new(:violation, :first_tick, :last_tick)

      # `config` is the scenario's translated `invariants:` block (job keys
      # already resolved to ids).
      def self.build(config, job_ids:)
        config = config.to_h.stringify_keys
        new(
          job_ids: job_ids,
          only: config["only"],
          except: config["except"],
          sustain: config["sustain"],
          options: config["options"],
          expected: config["expected"]
        )
      end

      attr_reader :expected

      def initialize(job_ids:, only: nil, except: nil, sustain: nil, options: nil, expected: nil)
        @scope = Invariants::Scope.for_jobs(job_ids)
        @job_ids = Array(job_ids)
        keys = only.present? ? Array(only).map { |key| Invariants.fetch(key).key } : Invariants.keys
        Array(except).each { |key| Invariants.fetch(key) }
        @keys = keys - Array(except).map(&:to_s)
        @sustain = DEFAULT_SUSTAIN_TICKS.merge(sustain.to_h.transform_keys(&:to_s).transform_values(&:to_i))
        @options = build_options(options.to_h.transform_keys(&:to_s))
        @expected = Array(expected).map { |entry| build_expected(entry.to_h.stringify_keys) }
        @expected_seen = Set.new
        @streaks = {}
      end

      # Evaluates once and returns the failure lines for every unexpected
      # violation that has now persisted for its sustain window.
      def observe!(tick)
        report = evaluate
        failures = error_lines(tick, report)
        present = {}
        report.violations.each do |violation|
          fingerprint = violation.fingerprint
          present[fingerprint] = true
          if (expectation = expected.find { |entry| entry.matches?(violation) })
            @expected_seen << expectation
            next
          end

          streak = @streaks[fingerprint] ||= Streak.new(violation, tick, tick)
          streak.violation = violation
          streak.last_tick = tick
          failures << line(violation, streak) if sustained?(streak)
        end
        @streaks.select! { |fingerprint, _| present.key?(fingerprint) }
        failures + ungraded_landing_lines(tick)
      end

      # The end-of-scenario check. A quiescent world stays as it is, so every
      # unexpected violation still present fails; required expectations that
      # never appeared fail too.
      def finish!(tick, quiescent:)
        failures = []
        if quiescent
          report = evaluate
          failures.concat(error_lines(tick, report))
          report.violations.each do |violation|
            if (expectation = expected.find { |entry| entry.matches?(violation) })
              @expected_seen << expectation
              next
            end

            streak = @streaks[violation.fingerprint] || Streak.new(violation, tick, tick)
            failures << line(violation, streak, final: true)
          end
        end
        failures.concat(ungraded_landing_lines(tick))
        expected.each do |expectation|
          next unless expectation.required
          next if @expected_seen.include?(expectation)

          failures << "expected invariant violation never observed: #{expectation.label}"
        end
        failures
      end

      private

      attr_reader :scope, :keys, :sustain, :options

      def ungraded_landing_lines(tick)
        return [] if @job_ids.empty?

        Workflow.where(job_id: @job_ids, trigger_kind: LANDING_TRIGGER_KINDS).includes(:steps).flat_map do |workflow|
          steps = workflow.steps.sort_by(&:position)
          steps.each_with_index.filter_map do |land, index|
            next unless land.state == "succeeded"
            next ungraded_solo_landing_line(tick, workflow, steps, index) if SOLO_MERGE_KINDS.include?(land.kind)
            next unless TRAIN_LAND_KINDS.include?(land.kind)

            earlier = steps.first(index)
            rebase_index = earlier.rindex { |candidate| candidate.kind == "merge_train_rebase" && candidate.state == "succeeded" }
            next unless rebase_index

            window = earlier.drop(rebase_index + 1)
            next if window.any? { |candidate| candidate.kind == "grader_collect" && candidate.state == "succeeded" }
            next if trusted_clean_rebase_carry?(workflow, window)

            collects = window.select { |candidate| candidate.kind == "grader_collect" }
              .map { |candidate| "##{candidate.id} #{candidate.state}#{candidate.details.to_h["skip_reason"].present? ? " (#{candidate.details.to_h["skip_reason"]})" : ""}" }
            "tick #{tick}: invariant #{UNGRADED_TRAIN_LANDING} Workflow ##{workflow.id}: #{land.kind} Step ##{land.id} landed after " \
              "merge_train_rebase Step ##{steps[rebase_index].id} without a passing grade of the rebased tree " \
              "(grader_collect after the rebase: #{collects.presence&.join(', ') || 'none'})"
          end
        end
      end

      def ungraded_solo_landing_line(tick, workflow, steps, index)
        land = steps[index]
        detail_key = Steps::AutoMergeControl::BASE_MOVE_REBASE_DETAIL
        rebase_index = steps.first(index + 1).rindex do |candidate|
          SOLO_MERGE_KINDS.include?(candidate.kind) && candidate.details.to_h[detail_key].is_a?(Hash)
        end
        return nil unless rebase_index

        rebase = steps[rebase_index].details.to_h[detail_key]
        if rebase_index == index
          return nil if graded_base_kept?(rebase)
          return nil if rebase["carried"] == true && workflow.job.repository.trust_clean_rebase_grade?

          return "tick #{tick}: invariant #{UNGRADED_SOLO_LANDING} Workflow ##{workflow.id}: #{land.kind} Step ##{land.id} merged its own " \
            "clean rebase onto a moved base (#{rebase["validated_base_sha"].to_s.first(12)} -> #{rebase["base_sha"].to_s.first(12)}) " \
            "without re-grading the rebased tree (carried: #{rebase["carried"].inspect}, #{rebase["reason"]})"
        end

        window = steps[(rebase_index + 1)...index]
        return nil if window.any? { |candidate| candidate.kind == "grader_collect" && candidate.state == "succeeded" }

        "tick #{tick}: invariant #{UNGRADED_SOLO_LANDING} Workflow ##{workflow.id}: #{land.kind} Step ##{land.id} merged after " \
          "the base-moving rebase in #{steps[rebase_index].kind} Step ##{steps[rebase_index].id} without a passing grader_collect in between"
      end

      # The train's grade loop after the rebase was retired because the
      # rebase carried the grade, which only a repository that trusts clean
      # rebases allows.
      def trusted_clean_rebase_carry?(workflow, window)
        return false unless workflow.job.repository.trust_clean_rebase_grade?

        collects = window.select { |candidate| candidate.kind == "grader_collect" }
        return false if collects.empty?

        collects.all? { |candidate| candidate.state == "skipped" && candidate.details.to_h["skip_reason"] == "landing_validation_cached" } &&
          workflow.artifact(LandingValidationCache::ARTIFACT_KEY).to_h["validation_source"] == "clean_rebase"
      end

      # What the merged tree can share with the graded one: the same base
      # commit, or a base with the same tree.
      def graded_base_kept?(rebase)
        return true if rebase["validated_base_sha"].present? && rebase["validated_base_sha"] == rebase["base_sha"]

        rebase["validated_base_tree_sha"].present? && rebase["validated_base_tree_sha"] == rebase["base_tree_sha"]
      end

      def evaluate
        Invariants.evaluate(now: Time.current, scope: scope, only: keys, options: options)
      end

      def build_options(overrides)
        keys.index_with do |key|
          invariant = Invariants.fetch(key)
          kept = KEEP_DURATION_OPTIONS.fetch(key, [])
          zeroed = invariant.defaults.each_with_object({}) do |(name, value), result|
            result[name] = 0.seconds if value.is_a?(ActiveSupport::Duration) && !kept.include?(name)
          end
          custom = overrides.fetch(key, {}).to_h.to_h do |name, value|
            name = name.to_sym
            default = invariant.defaults[name]
            [ name, default.is_a?(ActiveSupport::Duration) && value.is_a?(Numeric) ? value.seconds : value ]
          end
          zeroed.merge(custom)
        end
      end

      def build_expected(entry)
        key = Invariants.fetch(entry.fetch("invariant")).key
        Expected.new(
          invariant: key,
          job_id: entry["job"],
          discriminator: entry["discriminator"].presence,
          required: entry.fetch("required", false) == true,
          reason: entry["reason"]
        )
      end

      def sustained?(streak)
        streak.last_tick - streak.first_tick + 1 >= sustain.fetch(streak.violation.invariant, FALLBACK_SUSTAIN_TICKS)
      end

      def error_lines(tick, report)
        report.errors.map do |result|
          "tick #{tick}: invariant #{result.key} raised #{result.error.class}: #{result.error.message}"
        end
      end

      def line(violation, streak, final: false)
        span = final ? "still present when the scenario ended (first seen tick #{streak.first_tick})" : "held ticks #{streak.first_tick}..#{streak.last_tick}"
        "tick #{streak.last_tick}: invariant #{violation.invariant} #{violation.fingerprint} #{span}: #{violation.message}"
      end
    end
  end
end
