module Monitors
  module Investigations
    # Everything an investigation is given about a failure: the whole failing
    # run, not a summary of it (DOC-49 section 10 step 4). It reads only stored
    # records, and every value is redacted before it leaves here.
    #
    # Text evidence is capped per artifact and in total so the Job's input stays
    # a size an agent can read; whatever is cut is marked and stays readable
    # through `monitor_runs`. A screenshot is a reference, never inline bytes.
    class Input
      ARTIFACT_BYTES = 32 * 1024
      TOTAL_ARTIFACT_BYTES = 256 * 1024
      FLAKE_LIMIT = 20

      def initialize(incident, redactor: Redactor.new)
        @incident = incident
        @redactor = redactor
        @budget = TOTAL_ARTIFACT_BYTES
      end

      def call
        @redactor.redact({
          incident: incident_facts,
          monitor: monitor_facts,
          target: target_facts,
          version: version_facts,
          failing_run: run_facts(failing_run),
          confirmation_repeats: repeats.map { |run| run_facts(run) },
          last_passing_run: last_passing_run && run_facts(last_passing_run, with_artifacts: false),
          flake_history: flake_history,
          revisions: revisions
        }).deep_stringify_keys
      end

      private

      attr_reader :incident

      def monitor = incident.monitor
      # The failed run the confirmation started from; its repeats, which also
      # failed, are carried beside it.
      def failing_run = incident.failing_root_run

      def incident_facts
        {
          id: incident.id, step_id: incident.step_id, outcome_code: incident.outcome_code, failure_count: incident.failure_count,
          opened_at: incident.opened_at&.iso8601, failing_run_id: failing_run.id
        }
      end

      def monitor_facts
        {
          id: monitor.id, name: monitor.name, interval_minutes: monitor.interval_minutes, alert_policy: monitor.alert_policy,
          product_regression_handling: monitor.product_regression_handling, flake_count: monitor.flake_count
        }
      end

      def target_facts
        target = monitor.target
        { id: target.id, name: target.name, base_url: target.base_url, allowed_hosts: target.allowed_hosts, repository: target.repository&.slug }
      end

      # The version that ran, with its steps, assertions and script sources, and
      # the source of every shared module it pins.
      def version_facts
        version = failing_run.monitor_version
        { number: version.number, definition: version.definition, modules: module_sources(version) }
      end

      def module_sources(version)
        version.module_references.filter_map do |reference|
          shared_module = SharedModule.find_by(name: reference["name"])
          source = shared_module&.versions&.find_by(number: reference["version"])&.source
          { name: reference["name"], version: reference["version"], source: source } if source
        end
      end

      # One run: its inspection (every step's outcome, expected and actual
      # values, request and response, timings) with the text of each artifact.
      def run_facts(run, with_artifacts: true)
        inspected = RunInspection.new(run).call
        inspected = with_budgeted_artifacts(inspected) if with_artifacts
        inspected[:run].merge(run_id: run.id, steps: inspected[:steps], teardown: inspected[:teardown])
      end

      def with_budgeted_artifacts(inspected)
        steps = inspected[:steps].map { |step| step.merge(artifacts: step[:artifacts].map { |artifact| budgeted(artifact) }) }
        teardown = inspected[:teardown].map { |step| step.merge(artifacts: step[:artifacts].map { |artifact| budgeted(artifact) }) }
        inspected.merge(steps: steps, teardown: teardown)
      end

      def budgeted(artifact)
        return artifact if artifact[:content].nil?

        text = artifact[:content].byteslice(0, [ ARTIFACT_BYTES, @budget ].min).to_s.scrub
        @budget -= text.bytesize
        artifact.merge(content: text, truncated: artifact[:truncated] || text.bytesize < artifact[:byte_size])
      end

      def repeats
        Run.where(repeat_of_run_id: failing_run.id).order(:id).to_a
      end

      def last_passing_run
        @last_passing_run ||= Run.history.where(monitor_id: monitor.id, state: "passed")
          .where(started_at: ...(failing_run.started_at || failing_run.queued_at)).order(started_at: :desc, id: :desc).first
      end

      def flake_history
        failed_ids = Run.history.failures.where(monitor_id: monitor.id, trigger: "schedule").pluck(:id)
        flaked = Run.where(repeat_of_run_id: failed_ids, trigger: "confirmation_repeat", state: "passed").order(id: :desc).limit(FLAKE_LIMIT).pluck(:repeat_of_run_id)
        { count: monitor.flake_count, last_flake_at: monitor.last_flake_at&.iso8601, recent_flaked_run_ids: flaked }
      end

      def revisions
        {
          at_failure: failing_run.target_revision,
          at_last_pass: last_passing_run&.target_revision,
          deploys_between: DeploysBetween.for_run(failing_run)
        }
      end
    end
  end
end
