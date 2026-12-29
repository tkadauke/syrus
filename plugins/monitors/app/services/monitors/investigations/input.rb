module Monitors
  module Investigations
    # Everything an investigation is given about a confirmed failure: the whole
    # failing run, not a summary of it. It is split into named sections so a
    # Job prompt stays small while the agent can read each section in full
    # (read_monitor_investigation_input). Every section is built from stored
    # records only and passed through the redactor, so a secret never reaches
    # the agent.
    #
    # Sections:
    # - version: the monitor version that ran, with its steps, assertions and
    #   script source, and the variables it declares
    # - failing_run: every step result with outcome, expected and actual values,
    #   timings, request and response, screenshots (as references), browser
    #   console and network logs, script log lines and stacks
    # - confirmation_repeats: the repeats that confirmed the failure
    # - last_passing_run: the last run that passed, for comparison
    # - flake_history: the monitor's flake count and the runs that flaked
    # - revisions: the target's revision at the failure and at the last
    #   passing run, and the deploys in between
    class Input
      SECTIONS = %w[version failing_run confirmation_repeats last_passing_run flake_history revisions].freeze
      FLAKE_RUN_LIMIT = 20

      def initialize(incident, redactor: Redactor.new)
        @incident = incident
        @redactor = redactor
      end

      # The incident and the sections, as the first thing the agent reads.
      def overview
        facts = incident_facts
        {
          failure_id: @incident.id,
          failure: facts,
          incident: facts,
          sections: SECTIONS.map { |name| { name: name, available: available?(name) } },
          failing_run_id: root_run.id,
          last_passing_run_id: last_passing&.id
        }
      end

      def section(name)
        name = name.to_s
        return nil unless SECTIONS.include?(name)

        @redactor.redact(public_send(name).as_json)
      end

      def sections = SECTIONS.index_with { |name| section(name) }

      def version
        version = root_run.monitor_version
        return nil unless version

        { number: version.number, definition: version.definition, variables: version.definition["variables"] || {} }
      end

      def failing_run = inspect_run(root_run)

      def confirmation_repeats
        repeats = Run.history.where(repeat_of_run_id: root_run.id, trigger: "confirmation_repeat").order(:id)
        { count: repeats.size, runs: repeats.map { |run| inspect_run(run) } }
      end

      def last_passing_run = inspect_run(last_passing)

      def flake_history
        monitor = Monitor.find(@incident.monitor_id)
        flaked = Run.history.where(monitor_id: monitor.id, confirmation_state: "flake").order(id: :desc).limit(FLAKE_RUN_LIMIT)
        {
          flake_count: monitor.flake_count,
          last_flake_at: monitor.last_flake_at&.iso8601,
          recent_flaked_runs: flaked.map { |run| { run_id: run.id, started_at: run.started_at&.iso8601, step_id: failing_step_of(run)&.step_id, outcome: failing_step_of(run)&.outcome } }
        }
      end

      def revisions
        {
          at_failure: root_run.target_revision,
          at_last_passing_run: last_passing&.target_revision,
          deploys_between: DeploysBetween.for_run(root_run)
        }
      end

      private

      # The first failing run of the confirmation: the incident's runs are the
      # repeats that confirmed it.
      def root_run = @root_run ||= @incident.first_run.repeat_of_run || @incident.first_run

      def last_passing
        return @last_passing if defined?(@last_passing)

        moment = root_run.started_at || root_run.queued_at
        @last_passing = Run.history.where(monitor_id: @incident.monitor_id, state: "passed")
          .where(started_at: ...moment).order(started_at: :desc, id: :desc).first
      end

      def available?(name)
        name != "last_passing_run" || !last_passing.nil?
      end

      def inspect_run(run)
        run && RunInspection.new(run).call
      end

      def failing_step_of(run)
        run.step_results.detect(&:failing?)
      end

      def incident_facts
        monitor = @incident.monitor
        {
          id: @incident.id,
          failure_id: @incident.id,
          monitor: { id: monitor.id, name: monitor.name },
          target: { id: monitor.target_id, name: monitor.target.name },
          step_id: @incident.step_id,
          outcome_code: @incident.outcome_code,
          failure_count: @incident.failure_count,
          opened_at: @incident.opened_at&.iso8601,
          last_failure_at: @incident.last_failure_at&.iso8601
        }
      end
    end
  end
end
