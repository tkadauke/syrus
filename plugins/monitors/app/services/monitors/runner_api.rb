require "base64"

module Monitors
  # The narrow API a runner uses to report one run: start it, record a step
  # result, attach an artifact and finish it. It is bound to one run, so a
  # runner can only ever write to the run it was started for, and it has no
  # other public operation. Every value it stores is redacted first.
  class RunnerApi
    OPERATIONS = %w[start credentialed_request record_step_result attach_artifact finish].freeze
    FINISH_OUTCOMES = %w[completed cancelled].freeze

    def initialize(run, worker_hostname: nil, redactor: Redactor.new)
      @run = run
      @worker_hostname = worker_hostname
      @redactor = redactor
    end

    # Moves the run from queued to running and returns what the runner needs
    # to execute it: the version's definition and the target.
    def start
      with_run(expected: "queued") do |run|
        run.worker_hostname = @worker_hostname
        run.begin_execution!
        Result.ok(start_payload(run))
      end
    end

    # Performs one HTTP request that carries one of the credentials the
    # definition names. The request runs here, inside the broker's lease, which
    # authorizes and audits it against the run's acting user and the request's
    # host and is released when the response is in. The credential material
    # never reaches the runner, so revocation or expiry stops further use, and
    # a finished run refuses. Its secrets are added to what this API redacts.
    def credentialed_request(ref:, url:, method: "GET", headers: {}, body: nil, timeout_ms: 30_000)
      with_run(expected: "running") do |run|
        name = ref.to_s
        next Result.refused(Refusal.new(:credential_unavailable, ref: name)) unless credential_refs(run).include?(name)

        credential_name = run.execution_target.credential_name_for(name)
        uri = CredentialedRequest.allowed_uri(url, run.execution_target.allowed_hosts)
        next Result.refused(Refusal.new(:credential_unavailable, ref: name)) unless credential_name && uri

        request = CredentialedRequest.new(uri: uri, method: method, headers: headers.to_h, body: body, timeout_ms: timeout_ms)
        response = CredentialLookup.with_request(credential_name, user: acting_user(run), host: uri.host, url: uri.to_s) do |resolved|
          @redactor = @redactor.with_secrets(resolved.secrets)
          request.with_headers(resolved.headers).call
        end
        heartbeat(run)
        Result.ok(response)
      rescue CredentialLookup::Unavailable
        Result.refused(Refusal.new(:credential_unavailable, ref: name))
      end
    end

    # Records the typed outcome of one step. The value says whether
    # cancellation was requested, so the runner can stop between steps.
    def record_step_result(step_id:, outcome:, fields:, duration_ms:, position:, phase: "steps", started_at: nil)
      with_run(expected: "running") do |run|
        refusal = step_result_refusal(run, step_id.to_s, phase.to_s, outcome.to_s, fields)
        next Result.refused(refusal) if refusal

        result = run.step_results.build(
          step_id: step_id.to_s, phase: phase.to_s, position: position, outcome: outcome.to_s,
          fields: @redactor.redact(fields.to_h.stringify_keys), duration_ms: duration_ms, started_at: started_at
        )
        next Result.refused(invalid(result)) unless result.save

        heartbeat(run)
        Result.ok(cancel_requested: run.cancel_requested_at.present?)
      end
    end

    # Attaches evidence to a recorded step result. Text is redacted; a
    # screenshot arrives base64 encoded.
    def attach_artifact(step_id:, kind:, phase: "steps", content: nil, content_base64: nil, content_type: nil)
      with_run(expected: "running") do |run|
        kind_spec = ArtifactKinds.fetch(kind)
        next Result.refused(Refusal.new(:artifact_kind_unknown, kind: kind.to_s)) unless kind_spec

        step_result = run.step_results.find_by(step_id: step_id.to_s, phase: phase.to_s)
        next Result.refused(Refusal.new(:step_unknown, step_id: step_id.to_s, phase: phase.to_s)) unless step_result

        artifact = build_artifact(step_result, kind_spec, content, content_base64, content_type)
        next Result.refused(artifact) if artifact.is_a?(Refusal)
        next Result.refused(invalid(artifact)) unless artifact.save

        heartbeat(run)
        Result.ok(artifact_id: artifact.id)
      end
    end

    # Ends the run. `completed` becomes passed or failed from the recorded step
    # results; `cancelled` ends a run the runner stopped on request.
    def finish(outcome:)
      with_run(expected: "running") do |run|
        next Result.refused(Refusal.new(:outcome_invalid, outcome: outcome.to_s)) unless FINISH_OUTCOMES.include?(outcome.to_s)

        if outcome.to_s == "cancelled"
          run.record_cancellation!
        else
          missing = missing_step_ids(run)
          next Result.refused(Refusal.new(:results_incomplete, missing: missing)) if missing.any?

          run.any_failing_result? ? run.record_failure! : run.record_pass!
        end
        Result.ok(state: run.state)
      end
    end

    private

    # The reference names the enabled steps use.
    def credential_refs(run)
      version = run.execution_version
      (version.steps + version.teardown_steps).flat_map do |step|
        StepTypes.fetch(step["type"])&.credential_refs(step["config"].to_h) || []
      end.uniq
    end

    def with_run(expected:)
      @run.with_lock do
        unless @run.state == expected
          next Result.refused(Refusal.new(:run_state_invalid, state: @run.state, expected: expected))
        end

        yield @run
      end
    end

    # No credential material is part of the start payload: the runner asks
    # for credentialed requests to be made for it (`credentialed_request`).
    def start_payload(run)
      version = run.execution_version
      target = run.execution_target
      {
        run_id: run.id,
        monitor: run.monitor&.name,
        trigger: run.trigger,
        target_revision: run.target_revision,
        version_number: run.monitor_version&.number,
        target: { name: target.name, base_url: target.base_url, allowed_hosts: target.allowed_hosts },
        modules: module_sources(version),
        definition: version.definition
      }
    end

    # The source of each shared module the definition declares, at the version
    # it pinned, for scripts that import it (`monitor:<name>`).
    def module_sources(version)
      references = version.module_references
      return {} if references.empty?

      modules = SharedModule.where(name: references.map { |reference| reference["name"] }).index_by(&:name)
      versions = SharedModuleVersion.where(shared_module_id: modules.values.map(&:id))
        .index_by { |candidate| [candidate.shared_module_id, candidate.number] }
      references.each_with_object({}) do |reference, sources|
        shared_module = modules[reference["name"]]
        shared = shared_module && versions[[shared_module.id, reference["version"]]]
        sources[reference["name"]] = { version: shared.number, source: shared.source } if shared
      end
    end

    # Who the run's credentials are leased for: the user who requested a dry
    # run, otherwise the author of the version being run.
    def acting_user(run)
      user_id = run.requested_by_user_id || run.monitor_version&.created_by_user_id
      user_id && Syrus::Host::UserRecord.find_by(id: user_id)
    end

    def heartbeat(run) = run.update_columns(last_heartbeat_at: Time.current)

    def step_result_refusal(run, step_id, phase, outcome, fields)
      return Refusal.new(:outcome_invalid, outcome: outcome) unless Outcomes.fetch(outcome)
      return Refusal.new(:outcome_fields_invalid, outcome: outcome) unless Outcomes.fields_valid?(outcome, fields.to_h.stringify_keys)

      version = run.execution_version
      known = phase == "teardown" ? version.teardown_steps : version.steps
      return Refusal.new(:step_unknown, step_id: step_id, phase: phase) unless known.any? { |step| step["id"] == step_id }
      return Refusal.new(:step_result_duplicate, step_id: step_id) if run.step_results.exists?(step_id: step_id, phase: phase)

      nil
    end

    def build_artifact(step_result, kind_spec, content, content_base64, content_type)
      if kind_spec.binary
        return Refusal.new(:artifact_content_invalid, kind: kind_spec.name) if content_base64.nil? || !content.nil?

        data = decode(content_base64)
        return Refusal.new(:artifact_content_invalid, kind: kind_spec.name) if data.nil?

        build(step_result, kind_spec, content_type, payload_blob: data, size: data.bytesize)
      else
        return Refusal.new(:artifact_content_invalid, kind: kind_spec.name) if content.nil? || !content_base64.nil?

        text = redact_content(content.to_s, content_type)
        build(step_result, kind_spec, content_type, content: text, size: text.bytesize)
      end
    end

    # JSON evidence is redacted as a structure first, so secret-named keys
    # (headers such as `Set-Cookie`) are masked before any string scrubbing.
    def redact_content(text, content_type)
      if content_type.to_s.start_with?("application/json")
        begin
          return JSON.pretty_generate(@redactor.redact(JSON.parse(text)))
        rescue JSON::ParserError
          nil
        end
      end
      @redactor.redact(text)
    end

    def build(step_result, kind_spec, content_type, size:, **payload)
      return Refusal.new(:artifact_too_large, max_bytes: ArtifactKinds::MAX_BYTES) if size > ArtifactKinds::MAX_BYTES

      step_result.artifacts.build(kind: kind_spec.name, content_type: content_type, byte_size: size, **payload)
    end

    def decode(encoded)
      Base64.strict_decode64(encoded.to_s)
    rescue ArgumentError
      nil
    end

    def missing_step_ids(run)
      recorded = run.step_results.where(phase: "steps").pluck(:step_id)
      run.execution_version.steps.map { |step| step["id"] } - recorded
    end

    def invalid(record)
      error = record.errors.first
      Refusal.new(:record_invalid, record: record.class.name.demodulize.underscore, attribute: error.attribute.to_s, reason: error.type.to_s)
    end
  end
end
