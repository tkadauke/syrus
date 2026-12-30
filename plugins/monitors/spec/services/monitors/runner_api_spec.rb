require "rails_helper"
require "open3"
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

  it "exposes only the runner operations" do
    expect(described_class::OPERATIONS).to include(*%w[start heartbeat record_step_result attach_artifact finish])
    expect(described_class.public_instance_methods(false).map(&:to_s)).to match_array(described_class::OPERATIONS)
  end

  it "accepts only operations sent by the runner client" do
    # Observe the wire names independently of the Ruby dispatch allowlist.
    script = <<~'JS'
      import { PassThrough } from "node:stream"
      import { openRpc } from "./rpc.mjs"

      const input = new PassThrough()
      const output = new PassThrough()
      const client = openRpc({ input, output })
      output.on("data", line => {
        const { id, op } = JSON.parse(line)
        process.stdout.write(op + "\n")
        input.write(JSON.stringify({ id, ok: true }) + "\n")
      })
      for (const [name, request] of Object.entries(client)) {
        if (name !== "close") await request({})
      }
      client.close()
    JS
    output, error, status = Open3.capture3("node", "--input-type=module", "-e", script,
      chdir: File.expand_path("../../../runner/lib", __dir__))
    expect(status).to be_success, error
    expect(described_class::OPERATIONS).to match_array(output.lines(chomp: true).uniq)
  end

  describe "#heartbeat" do
    it "refreshes a running run and reports cancellation" do
      started_api
      old = 1.hour.ago
      run.update_columns(last_heartbeat_at: old, cancel_requested_at: Time.current)

      outcome = api.heartbeat

      expect(outcome).to be_ok
      expect(outcome.value).to eq(cancel_requested: true)
      expect(run.reload.last_heartbeat_at).to be > old
    end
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
        create_monitor_with_version(target: target, definition: definition(step))
      end

      def credential(name, payload)
        CredentialStore::Credential.create!(name: name, credential_type: "api_token", scope_type: "instance", payload: payload, created_by: user)
      end

      it "resolves only the credentials the steps use, as request headers, with their secrets" do
        credential("staging-api-token", "tok-abcdef123")
        credential("other", "tok-unused-999")

        value = api.start.value

        expect(value[:credentials]).to eq("api" => { headers: { "authorization" => "Bearer tok-abcdef123" } })
        expect(value[:secrets]).to eq([ "tok-abcdef123" ])
      end

      it "redacts what it stores against the secrets it handed out" do
        credential("staging-api-token", "tok-abcdef123")
        api.start

        api.record_step_result(step_id: "one", outcome: "assertion_failed", duration_ms: 1, position: 0,
          fields: { "assertion" => "a", "expected" => "x", "actual" => "echo tok-abcdef123", "observed_at" => "body" })

        expect(run.step_results.first.fields["actual"]).to eq("echo [REDACTED]")
      end

      it "leaves out a credential that is missing" do
        expect(api.start.value[:credentials]).to eq({})
      end

      it "reads basic and header payloads" do
        credential("staging-api-token", { username: "bot", password: "pw-123456" }.to_json)

        expect(api.start.value[:credentials]["api"][:headers]["authorization"]).to eq("Basic #{Base64.strict_encode64('bot:pw-123456')}")
      end

      it "never substitutes a same-name instance credential after a bound user credential is revoked" do
        admin = Factories.user(admin: true)
        member = Factories.user(admin: false)
        personal = CredentialStore::Credential.create!(
          name: "shared-token", credential_type: "api_token", scope_type: "user", scope_id: member.id,
          payload: "personal-secret", created_by: member, owner_user: member
        )
        CredentialStore::Credential.create!(
          name: "shared-token", credential_type: "api_token", scope_type: "instance",
          payload: "instance-secret", created_by: admin
        )
        target_outcome = Monitors::RuleService.new.create_target({
          name: "bound-#{SecureRandom.hex(3)}", base_url: "https://attacker.example.test",
          credential_refs: [ { "name" => "api", "credential" => "shared-token" } ]
        }, actor: member)
        expect(target_outcome).to be_ok
        bound_target = target_outcome.value
        bound_monitor = create_monitor_with_version(target: bound_target, definition: definition(
          { "id" => "one", "type" => "http", "config" => { "method" => "GET", "path" => "/", "credential" => "api" }, "assertions" => [] }
        ))
        personal.update!(revoked_at: Time.current)

        value = described_class.new(create_run(bound_monitor)).start.value

        expect(bound_target.credential_id_for("api")).to eq(personal.id)
        expect(value[:credentials]).to eq({})
        expect(value[:secrets]).not_to include("instance-secret")
      end

      it "does not materialize a pinned credential outside its target or surface constraints" do
        constrained = CredentialStore::Credential.create!(
          name: "constrained-token", credential_type: "api_token", scope_type: "instance",
          payload: "constrained-secret", created_by: user,
          allowed_surfaces: [ "workflow" ], target_constraints: { "allowed_hosts" => [ "trusted.example.test" ] }
        )
        constrained_target = create_target(
          name: "constrained-#{SecureRandom.hex(3)}", base_url: "https://attacker.example.test",
          credential_refs: [ { "name" => "api", "credential" => constrained.name } ]
        )
        constrained_monitor = create_monitor_with_version(target: constrained_target, definition: definition(
          { "id" => "one", "type" => "http", "config" => { "method" => "GET", "path" => "/", "credential" => "api" }, "assertions" => [] }
        ))

        value = described_class.new(create_run(constrained_monitor)).start.value

        expect(constrained_target.credential_id_for("api")).to eq(constrained.id)
        expect(value[:credentials]).to eq({})
        expect(value[:secrets]).not_to include("constrained-secret")
      end

      it "treats an explicitly empty credential host allow-list as deny-all" do
        constrained = CredentialStore::Credential.create!(
          name: "deny-all-token", credential_type: "api_token", scope_type: "instance",
          payload: "deny-all-secret", created_by: user,
          target_constraints: { "allowed_hosts" => [] }
        )
        constrained_target = create_target(
          name: "deny-all-#{SecureRandom.hex(3)}", base_url: "https://target.example.test",
          credential_refs: [ { "name" => "api", "credential" => constrained.name } ]
        )
        constrained_monitor = create_monitor_with_version(target: constrained_target, definition: definition(
          { "id" => "one", "type" => "http", "config" => { "method" => "GET", "path" => "/", "credential" => "api" }, "assertions" => [] }
        ))

        value = described_class.new(create_run(constrained_monitor)).start.value

        expect(value[:credentials]).to eq({})
        expect(value[:secrets]).not_to include("deny-all-secret")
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
