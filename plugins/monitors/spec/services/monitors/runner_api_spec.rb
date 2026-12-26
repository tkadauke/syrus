require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::RunnerApi, :monitors do
  let(:monitor_definition) do
    definition(
      { "id" => "one", "type" => "fake", "config" => {}, "assertions" => [] },
      { "id" => "two", "type" => "fake", "config" => {}, "assertions" => [] },
      teardown: [ { "id" => "cleanup", "type" => "fake", "config" => {}, "assertions" => [] } ]
    )
  end
  let(:monitor) { create_monitor_with_version(definition: monitor_definition) }
  let(:run) { create_run(monitor) }
  let(:api) { described_class.new(run, worker_hostname: "worker-1") }

  def record(step_id, outcome = "passed", fields = {}, position: 0, phase: "steps")
    api.record_step_result(step_id: step_id, outcome: outcome, fields: fields, duration_ms: 7, position: position, phase: phase)
  end

  def started_api
    api.start
    api
  end

  it "has exactly the five operations of the runner API" do
    expect(described_class::OPERATIONS).to eq(%w[start credentialed_request record_step_result attach_artifact finish])
    expect(described_class.public_instance_methods(false).map(&:to_s)).to match_array(described_class::OPERATIONS)
  end

  describe "#start" do
    it "moves the run to running on the worker and returns the definition" do
      outcome = api.start

      expect(outcome).to be_ok
      expect(run.reload).to be_running
      expect(run.worker_hostname).to eq("worker-1")
      expect(run.last_heartbeat_at).to be_present
      expect(outcome.value[:definition]).to eq(monitor.current_version.definition)
      expect(outcome.value[:target]).to include(base_url: "https://staging.example.com")
      expect(outcome.value[:run_id]).to eq(run.id)
    end

    describe "shared modules" do
      def payload_with_modules(count)
        names = Array.new(count) { |index| "mod_#{index}_#{SecureRandom.hex(2).tr('0-9', 'a-j')}" }
        names.each { |name| Monitors::RuleService.new.create_shared_module(name: name, source: "export const x = 1;").tap { |outcome| expect(outcome).to be_ok } }
        references = names.map { |name| { "name" => name, "version" => 1 } }
        monitor = create_monitor_with_version(definition: definition({ "id" => "one", "type" => "fake", "config" => {}, "assertions" => [] }, modules: references))
        [ described_class.new(create_run(monitor), worker_hostname: "worker-1"), names ]
      end

      def module_query_count
        count = 0
        counter = ->(*, payload) { count += 1 if payload[:sql].include?("monitors_shared_module") }
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
        count
      end

      it "loads pinned module sources in a constant number of queries" do
        small_api, small_names = payload_with_modules(1)
        large_api, large_names = payload_with_modules(4)

        small = module_query_count { expect(small_api.start.value[:modules].keys).to eq(small_names) }
        large = module_query_count { expect(large_api.start.value[:modules].keys).to match_array(large_names) }

        expect(large).to eq(small)
      end
    end

    describe "credentials" do
      let(:target) { create_target(name: "t-#{SecureRandom.hex(3)}", credential_refs: [ { "name" => "api", "credential" => "staging-api-token" }, { "name" => "unused", "credential" => "other" } ]) }
      let(:monitor) do
        step = { "id" => "one", "type" => "http", "config" => { "method" => "GET", "path" => "/", "credential" => "api" }, "assertions" => [] }
        create_monitor_with_version(target: target, definition: definition(step)).tap do |created|
          created.current_version.update_columns(created_by_user_id: author.id)
        end
      end
      let(:author) { user }

      def credential(name, payload, **attributes)
        CredentialStore::Credential.create!({ name: name, credential_type: "api_token", scope_type: "instance", payload: payload, created_by: author }.merge(attributes))
      end

      # A stand-in for the HTTP call, so the specs observe what it was given
      # and whether the lease was active when it ran.
      let(:seen) { [] }

      before do
        allow_any_instance_of(Monitors::CredentialedRequest).to receive(:call) do |request|
          headers = request.instance_variable_get(:@headers)
          seen << { headers: headers, lease_active: lease_active? }
          { status: 200, headers: { "x" => "y" }, body: "echo #{headers['authorization']}" }
        end
      end

      def lease_active?
        events = CredentialStore::CredentialAccessEvent.where(tool_name: "monitors")
        events.where(action: "lease", result: "allowed").exists? && !events.where(action: "revoke").exists?
      end

      def lease(ref = "api", url: "https://staging.example.com/health")
        api.start
        api.credentialed_request(ref: ref, url: url)
      end

      it "puts no credential material in the start payload" do
        credential("staging-api-token", "tok-abcdef123")

        value = api.start.value

        expect(value).not_to include(:credentials, :secrets)
        expect(value.to_s).not_to include("tok-abcdef123")
        expect(CredentialStore::CredentialAccessEvent.where(tool_name: "monitors")).to be_empty
      end

      it "makes the request with the credential's headers while the lease is active, and only while running" do
        credential("staging-api-token", "tok-abcdef123")

        expect(api.credentialed_request(ref: "api", url: "https://staging.example.com/").refusals.map(&:code)).to eq([ :run_state_invalid ])
        value = lease.value

        expect(seen).to eq([ { headers: { "authorization" => "Bearer tok-abcdef123" }, lease_active: true } ])
        expect(value).to include(status: 200)
        expect(value.to_s).not_to include("tok-abcdef123")
        expect(lease_active?).to be(false)
      end

      it "returns no credential material to the runner" do
        credential("staging-api-token", "tok-abcdef123")

        expect(lease.value.to_s).not_to include("tok-abcdef123")
      end

      it "refuses a host the target does not allow, without leasing" do
        credential("staging-api-token", "tok-abcdef123")

        expect(lease("api", url: "https://evil.example.org/").refusals.map(&:code)).to eq([ :credential_unavailable ])
        expect(seen).to be_empty
        expect(CredentialStore::CredentialAccessEvent.where(tool_name: "monitors")).to be_empty
      end

      it "refuses a reference no step uses" do
        credential("other", "tok-unused-999")

        result = lease("unused")

        expect(result.refusals.map(&:code)).to eq([ :credential_unavailable ])
        expect(CredentialStore::CredentialAccessEvent.where(tool_name: "monitors")).to be_empty
      end

      it "refuses once the run is no longer running, so the secret is not usable after the run ends" do
        credential("staging-api-token", "tok-abcdef123")
        api.start
        run.update_columns(state: "passed")

        expect(api.credentialed_request(ref: "api", url: "https://staging.example.com/").refusals.map(&:code)).to eq([ :run_state_invalid ])
      end

      it "leases afresh for every request, so a revocation takes effect at the next one" do
        record = credential("staging-api-token", "tok-abcdef123")
        api.start
        expect(lease).to be_ok

        record.update!(revoked_at: Time.current)

        expect(api.credentialed_request(ref: "api", url: "https://staging.example.com/").refusals.map(&:code)).to eq([ :credential_unavailable ])
        expect(seen.size).to eq(1)
      end

      it "uses a lease that expires shortly after the request" do
        credential("staging-api-token", "tok-abcdef123")
        expect(CredentialStore::Broker).to receive(:with_credential_payload)
          .with(hash_including(expires_in: Monitors::CredentialLookup::LEASE_TTL)).at_least(:once).and_call_original

        lease
      end

      it "redacts what it stores against the secrets it leased" do
        credential("staging-api-token", "tok-abcdef123")
        lease

        api.record_step_result(step_id: "one", outcome: "assertion_failed", duration_ms: 1, position: 0,
          fields: { "assertion" => "a", "expected" => "x", "actual" => "echo tok-abcdef123", "observed_at" => "body" })

        expect(run.step_results.first.fields["actual"]).to eq("echo [REDACTED]")
      end

      it "refuses a credential that is missing" do
        expect(lease.refusals.map(&:code)).to eq([ :credential_unavailable ])
      end

      it "audits each lease it takes" do
        credential("staging-api-token", "tok-abcdef123")

        lease

        events = CredentialStore::CredentialAccessEvent.where(tool_name: "monitors", user: author)
        expect(events.pluck(:action, :result)).to include([ "lease", "allowed" ])
      end

      it "refuses another user's credential" do
        other = user
        credential("staging-api-token", "tok-someone-else", scope_type: "user", scope_id: other.id, created_by: other)

        expect(lease.refusals.map(&:code)).to eq([ :credential_unavailable ])
      end

      it "refuses a credential whose destination constraints exclude the target host" do
        credential("staging-api-token", "tok-abcdef123", target_constraints: { "allowed_hosts" => [ "elsewhere.example.com" ] })

        expect(lease.refusals.map(&:code)).to eq([ :credential_unavailable ])
        denied = CredentialStore::CredentialAccessEvent.where(tool_name: "monitors", result: "denied")
        expect(denied.pluck(:denial_reason)).to include("host not allowed")
      end

      it "leases nothing when no user is known to act" do
        credential("staging-api-token", "tok-abcdef123")
        run.monitor_version.update_columns(created_by_user_id: nil)

        expect(lease.refusals.map(&:code)).to eq([ :credential_unavailable ])
      end

      it "reads basic and header payloads" do
        credential("staging-api-token", { username: "bot", password: "pw-123456" }.to_json)

        lease
        expect(seen.last[:headers]["authorization"]).to eq("Basic #{Base64.strict_encode64('bot:pw-123456')}")
      end
    end

    it "refuses a run that is not queued" do
      api.start

      outcome = described_class.new(run.reload).start

      expect(outcome.codes).to eq([ :run_state_invalid ])
      expect(outcome.refusals.first.fields).to include(state: "running", expected: "queued")
    end

    it "refuses a run that was cancelled while queued" do
      run.record_cancellation!

      expect(described_class.new(run).start.codes).to eq([ :run_state_invalid ])
    end
  end

  describe "#record_step_result" do
    it "needs a running run" do
      expect(record("one").codes).to eq([ :run_state_invalid ])
    end

    it "stores a typed result and reports whether cancellation was requested" do
      started_api
      outcome = record("one", "assertion_failed", { "assertion" => "a", "expected" => 1, "actual" => 2, "observed_at" => "body" })

      expect(outcome).to be_ok
      expect(outcome.value).to eq(cancel_requested: false)
      expect(run.step_results.first).to have_attributes(step_id: "one", outcome: "assertion_failed", duration_ms: 7, phase: "steps")
    end

    it "tells the runner when cancellation was requested" do
      started_api
      run.update!(cancel_requested_at: Time.current)

      expect(record("one").value).to eq(cancel_requested: true)
    end

    it "refreshes the heartbeat" do
      started_api
      run.update_columns(last_heartbeat_at: 1.hour.ago)

      record("one")

      expect(run.reload.last_heartbeat_at).to be > 1.minute.ago
    end

    it "refuses an unknown outcome, mismatched fields, an unknown step and a repeat" do
      started_api

      expect(record("one", "exploded").codes).to eq([ :outcome_invalid ])
      expect(record("one", "timeout", { "deadline" => 1 }).codes).to eq([ :outcome_fields_invalid ])
      expect(record("nope").codes).to eq([ :step_unknown ])
      expect(record("cleanup").codes).to eq([ :step_unknown ])
      expect(record("one")).to be_ok
      expect(record("one").codes).to eq([ :step_result_duplicate ])
    end

    it "accepts teardown results under their own phase" do
      started_api

      expect(record("cleanup", phase: "teardown", position: 2)).to be_ok
    end

    it "redacts secrets from the fields it stores" do
      redacting = described_class.new(run, redactor: Monitors::Redactor.new(secrets: [ "s3cr3t-value" ]))
      redacting.start

      redacting.record_step_result(step_id: "one", outcome: "assertion_failed", duration_ms: 1, position: 0,
        fields: { "assertion" => "a", "expected" => "ok", "actual" => "got s3cr3t-value", "observed_at" => "body" })

      expect(run.step_results.first.fields["actual"]).to eq("got [REDACTED]")
    end
  end

  describe "#attach_artifact" do
    before do
      started_api
      record("one")
    end

    it "stores redacted text content" do
      outcome = api.attach_artifact(step_id: "one", kind: "response_body", content: "Authorization: Bearer abc.def-123", content_type: "text/plain")

      expect(outcome).to be_ok
      artifact = Monitors::Artifact.find(outcome.value[:artifact_id])
      expect(artifact.content).to eq("Authorization: Bearer [REDACTED]")
      expect(artifact.payload_blob).to be_nil
      expect(artifact.step_result.step_id).to eq("one")
    end

    it "redacts JSON evidence by key so Cookie, Set-Cookie and API-key headers never persist raw" do
      evidence = JSON.generate(
        "method" => "GET", "url" => "https://example.test/", "body" => nil,
        "headers" => { "Cookie" => "session=opaquevalue", "Set-Cookie" => "sid=abc123; HttpOnly", "X-Api-Key" => "keyvalue99", "accept" => "json" }
      )

      outcome = api.attach_artifact(step_id: "one", kind: "response_body", content: evidence, content_type: "application/json")

      content = Monitors::Artifact.find(outcome.value[:artifact_id]).content
      expect(content).not_to include("opaquevalue", "abc123", "keyvalue99")
      expect(JSON.parse(content)["headers"]).to include("Cookie" => "[REDACTED]", "Set-Cookie" => "[REDACTED]", "X-Api-Key" => "[REDACTED]", "accept" => "json")
    end

    it "stores a screenshot as a blob" do
      outcome = api.attach_artifact(step_id: "one", kind: "screenshot", content_base64: Base64.strict_encode64("png"), content_type: "image/png")

      artifact = Monitors::Artifact.find(outcome.value[:artifact_id])
      expect(artifact.payload_blob).to eq("png")
      expect(artifact.byte_size).to eq(3)
      expect(artifact.content).to be_nil
    end

    it "refuses an unknown kind, a missing step result, wrong content and too much content" do
      expect(api.attach_artifact(step_id: "one", kind: "video", content: "x").codes).to eq([ :artifact_kind_unknown ])
      expect(api.attach_artifact(step_id: "two", kind: "script_log", content: "x").codes).to eq([ :step_unknown ])
      expect(api.attach_artifact(step_id: "one", kind: "screenshot", content: "text").codes).to eq([ :artifact_content_invalid ])
      expect(api.attach_artifact(step_id: "one", kind: "screenshot", content_base64: "***").codes).to eq([ :artifact_content_invalid ])
      expect(api.attach_artifact(step_id: "one", kind: "script_log", content_base64: "eA==").codes).to eq([ :artifact_content_invalid ])
      expect(api.attach_artifact(step_id: "one", kind: "script_log", content: "a" * (Monitors::ArtifactKinds::MAX_BYTES + 1)).codes).to eq([ :artifact_too_large ])
    end
  end

  describe "#finish" do
    before { started_api }

    it "passes a run whose steps all passed" do
      record("one")
      record("two", position: 1)

      expect(api.finish(outcome: "completed").value).to eq(state: "passed")
      expect(run.reload).to be_passed
      expect(run.in_flight_monitor_id).to be_nil
    end

    it "fails a run with a failing step, from the recorded results" do
      record("one", "setup_failed", { "subject" => "variable:x" })
      record("two", "skipped", { "reason" => "earlier_step_failed" }, position: 1)

      expect(api.finish(outcome: "completed").value).to eq(state: "failed")
      expect(run.reload.counts_as_failure?).to be(true)
    end

    it "does not let a failing teardown fail the run" do
      record("one")
      record("two", position: 1)
      record("cleanup", "script_error", { "error_class" => "Error", "stack" => "x" }, position: 2, phase: "teardown")

      expect(api.finish(outcome: "completed").value).to eq(state: "passed")
    end

    it "refuses to finish with a step missing a result" do
      record("one")

      outcome = api.finish(outcome: "completed")

      expect(outcome.codes).to eq([ :results_incomplete ])
      expect(outcome.refusals.first.fields[:missing]).to eq([ "two" ])
      expect(run.reload).to be_running
    end

    it "cancels a run the runner stopped" do
      expect(api.finish(outcome: "cancelled").value).to eq(state: "cancelled")
      expect(run.reload).to be_cancelled
    end

    it "refuses an unknown finish outcome and a second finish" do
      expect(api.finish(outcome: "passed").codes).to eq([ :outcome_invalid ])
      api.finish(outcome: "cancelled")
      expect(api.finish(outcome: "cancelled").codes).to eq([ :run_state_invalid ])
    end
  end

  it "writes nothing to the Job models" do
    before = core_work_counts
    started_api
    record("one")
    record("two", position: 1)
    api.finish(outcome: "completed")

    expect(core_work_counts).to eq(before)
  end
end
