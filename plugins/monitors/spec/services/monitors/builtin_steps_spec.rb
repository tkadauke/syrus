require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/http_stub"

# Drives the built-in steps and assertions through the real Node runner and the
# runner API, against a local HTTP server.
RSpec.describe "Monitors built-in steps", :monitors do
  let(:release_responses) { Queue.new }
  let(:stub) do
    HttpStub.new do |request|
      case request.path
      when "/health" then [ 200, { "content-type" => "application/json", "x-build" => "abc" }, { state: "ok", items: [ 1, 2, 3 ], name: "syrus", count: 7, flag: true } ]
      when "/text" then [ 200, { "content-type" => "text/plain" }, "hello world" ]
      when "/denied" then [ 401, {}, "no" ]
      when "/forbidden" then [ 403, {}, "no" ]
      when "/boom" then [ 503, {}, "down" ]
      when "/delayed"
        # Latency is the input to the assertion, independent of the HTTP deadline.
        sleep 0.05
        [ 200, {}, "delayed" ]
      when "/slow"
        release_responses.pop(timeout: 60)
        [ 200, {}, "late" ]
      when "/echo" then [ 200, {}, { auth: request.headers["authorization"], body: request.body, type: request.headers["content-type"], method: request.method } ]
      when "/leak" then [ 200, {}, { echoed: request.headers["authorization"] } ]
      when "/created" then [ 201, {}, { id: "rec-42" } ]
      when "/records/rec-42" then [ 200, {}, { id: "rec-42", state: "found" } ]
      when "/flip" then (@flips = (@flips || 0) + 1; [ 200, {}, { state: @flips >= 3 ? "done" : "pending" } ])
      when %r{\A/api/v1/test-inboxes/qa(?:@|%40)example\.com/messages\z}
        [ 200, {}, { messages: [ { from: "robot@example.com", subject: "Welcome aboard", body: "Open https://example.com/confirm and continue", metadata: { kind: "welcome" } } ] } ]
      else [ 404, {}, "missing" ]
      end
    end
  end
  let(:target) { create_target(name: "t-#{SecureRandom.hex(3)}", base_url: stub.base_url, allowed_hosts: [], credential_refs: [ { "name" => "api", "credential" => "staging-api-token" } ]) }

  after do
    release_responses.close
    stub.stop
  end
  before { skip "node is not available" unless system("node --version", out: File::NULL, err: File::NULL) }

  def http(id, config = {}, assertions: [], extracts: [], **extra)
    { "id" => id, "type" => "http", "config" => { "method" => "GET", "path" => "/health", "timeout_ms" => 5_000 }.merge(config), "assertions" => assertions, "extracts" => extracts }.merge(extra)
  end

  def run_steps(*steps, teardown: [], variables: {}, target: self.target)
    monitor = create_monitor_with_version(target: target, definition: definition(*steps, teardown: teardown, variables: variables))
    run = create_run(monitor)
    Monitors::RunChannel.new(run, worker_hostname: "worker-1").call
    run.reload
  end

  def result_of(run, step_id) = run.step_results.find_by!(step_id: step_id)

  def assertion_failure(assertion, config: {})
    result_of(run_steps(http("s", config, assertions: [ assertion ])), "s")
  end

  def store_credential(payload, name: "staging-api-token")
    CredentialStore::Credential.create!(name: name, credential_type: "api_token", scope_type: "instance", payload: payload, created_by: user)
  end

  describe "http" do
    it "passes when every assertion holds and keeps the request and response as artifacts" do
      run = run_steps(http("one", {}, assertions: [
        { "id" => "ok", "type" => "status", "op" => "equals", "value" => 200 },
        { "id" => "state", "type" => "json", "path" => "$.state", "op" => "equals", "value" => "ok" },
        { "id" => "fast", "type" => "latency", "max_ms" => 4_000 }
      ]))

      expect(run).to be_passed
      result = result_of(run, "one")
      expect(result).to have_attributes(outcome: "passed", fields: {})
      expect(result.artifacts.map(&:kind)).to eq(%w[request_body response_body])
      expect(JSON.parse(result.artifacts.last.content)).to include("status" => 200)
      expect(stub.requests.first).to have_attributes(method: "GET", path: "/health")
    end

    it "sends the method, headers and a JSON body" do
      run = run_steps(http("one", { "method" => "POST", "path" => "/echo", "headers" => { "x-trace" => "t1" }, "body" => { "name" => "n" } }))

      expect(run).to be_passed
      request = stub.requests.first
      expect(request).to have_attributes(method: "POST", body: '{"name":"n"}')
      expect(request.headers).to include("content-type" => "application/json", "x-trace" => "t1")
    end

    it "sends a string body untouched and keeps its own content type" do
      run_steps(http("one", { "method" => "PUT", "path" => "/echo", "headers" => { "Content-Type" => "text/plain" }, "body" => "raw" }))

      expect(stub.requests.first).to have_attributes(method: "PUT", body: "raw")
      expect(stub.requests.first.headers["content-type"]).to eq("text/plain")
    end

    it "attaches a named credential as a bearer token" do
      store_credential("s3cret-token-value")
      run = run_steps(http("one", { "path" => "/echo", "credential" => "api" }))

      expect(run).to be_passed
      expect(stub.requests.first.headers["authorization"]).to eq("Bearer s3cret-token-value")
    end

    it "attaches basic and custom header credentials" do
      store_credential({ username: "bot", password: "pw-123456" }.to_json)
      run_steps(http("one", { "path" => "/echo", "credential" => "api" }))
      expect(stub.requests.last.headers["authorization"]).to eq("Basic #{Base64.strict_encode64('bot:pw-123456')}")

      CredentialStore::Credential.find_each { |credential| credential.update!(revoked_at: Time.current) }
      credential = store_credential({ header: "X-Api-Key", value: "key-abcdef" }.to_json)
      target.update!(credential_refs: target.credential_refs.map { |ref| ref.merge("credential_id" => credential.id) })
      run_steps(http("one", { "path" => "/echo", "credential" => "api" }))
      expect(stub.requests.last.headers["x-api-key"]).to eq("key-abcdef")
    end

    it "is setup_failed when the named credential cannot be resolved" do
      run = run_steps(http("one", { "path" => "/echo", "credential" => "api" }))

      expect(run).to be_failed
      expect(result_of(run, "one")).to have_attributes(outcome: "setup_failed", fields: { "subject" => "credential:api" })
      expect(stub.requests).to be_empty
    end

    it "classifies a 401 or 403 on a credentialed request as auth_failed, naming the credential" do
      store_credential("tok-value-1234")
      %w[/denied /forbidden].each do |path|
        run = run_steps(http("one", { "path" => path, "credential" => "api" }))
        expect(result_of(run, "one")).to have_attributes(outcome: "auth_failed", fields: { "credential" => "api" })
      end
    end

    it "treats a 401 without a credential as a status the assertions judge" do
      run = run_steps(http("one", { "path" => "/denied" }, assertions: [ { "id" => "ok", "type" => "status", "op" => "equals", "value" => 200 } ]))

      expect(result_of(run, "one")).to have_attributes(outcome: "assertion_failed", fields: hash_including("assertion" => "ok", "actual" => 401))
    end

    it "is unreachable, with the host and the transport error class, when nothing listens" do
      port = stub.port
      stub.stop
      dead = create_target(name: "dead-#{SecureRandom.hex(3)}", base_url: "http://127.0.0.1:#{port}", allowed_hosts: [])
      run = run_steps(http("one"), target: dead)

      expect(run).to be_failed
      expect(result_of(run, "one")).to have_attributes(outcome: "unreachable", fields: { "host" => "127.0.0.1:#{port}", "error_class" => "ECONNREFUSED" })
    end

    it "times out with its deadline when the response does not arrive in time" do
      run = run_steps(http("one", { "path" => "/slow", "timeout_ms" => 300 }))

      expect(result_of(run, "one")).to have_attributes(outcome: "timeout", fields: { "deadline" => 300, "last_state" => { "state" => "no_response" } })
    end

    it "does not follow a redirect to another host" do
      redirect = HttpStub.new { |_request| [ 302, { "location" => "http://evil.example.net/x" }, "" ] }
      other = create_target(name: "r-#{SecureRandom.hex(3)}", base_url: redirect.base_url, allowed_hosts: [])
      run = run_steps(http("one", {}, assertions: [ { "id" => "ok", "type" => "status", "op" => "in_range", "value" => [ 200, 299 ] } ]), target: other)

      expect(result_of(run, "one")).to have_attributes(outcome: "assertion_failed", fields: hash_including("actual" => 302))
      expect(redirect.requests.size).to eq(1)
    ensure
      redirect&.stop
    end
  end

  describe "the host allow-list" do
    it "refuses an absolute URL on a host the target does not allow, before any request is sent" do
      bystander = HttpStub.new { |_request| [ 200, {}, "x" ] }
      run = run_steps(http("one", { "path" => nil, "url" => "#{bystander.base_url}/health" }.compact))

      expect(run).to be_failed
      expect(result_of(run, "one")).to have_attributes(outcome: "setup_failed", fields: { "subject" => "host:#{bystander.host}" })
      expect(bystander.requests).to be_empty
    ensure
      bystander&.stop
    end

    it "allows an absolute URL on an allowed host" do
      run = run_steps(http("one", { "path" => nil, "url" => "#{stub.base_url}/text" }.compact))

      expect(run).to be_passed
    end

    it "checks the host on every poll attempt and refuses a templated host" do
      run = run_steps(http("one", { "url" => "http://{{target_host}}/x", "path" => nil }.compact), variables: { "target_host" => "evil.example.net" })

      expect(result_of(run, "one")).to have_attributes(outcome: "setup_failed", fields: { "subject" => "host:evil.example.net" })
    end
  end

  describe "assertions" do
    it "status: equals and in_range" do
      expect(assertion_failure({ "id" => "a", "type" => "status", "op" => "equals", "value" => 201 }))
        .to have_attributes(outcome: "assertion_failed", fields: { "assertion" => "a", "expected" => { "op" => "equals", "value" => 201 }, "actual" => 200, "observed_at" => "status" })
      expect(assertion_failure({ "id" => "a", "type" => "status", "op" => "in_range", "value" => [ 200, 299 ] }).outcome).to eq("passed")
      expect(assertion_failure({ "id" => "a", "type" => "status", "op" => "in_range", "value" => [ 300, 399 ] }).outcome).to eq("assertion_failed")
    end

    it "header: equals, contains, exists and missing" do
      expect(assertion_failure({ "id" => "h", "type" => "header", "name" => "Content-Type", "op" => "contains", "value" => "json" }).outcome).to eq("passed")
      expect(assertion_failure({ "id" => "h", "type" => "header", "name" => "x-build", "op" => "equals", "value" => "abc" }).outcome).to eq("passed")
      expect(assertion_failure({ "id" => "h", "type" => "header", "name" => "x-build", "op" => "exists" }).outcome).to eq("passed")
      expect(assertion_failure({ "id" => "h", "type" => "header", "name" => "x-nope", "op" => "missing" }).outcome).to eq("passed")
      failed = assertion_failure({ "id" => "h", "type" => "header", "name" => "x-build", "op" => "equals", "value" => "zzz" })
      expect(failed.fields).to eq("assertion" => "h", "expected" => { "op" => "equals", "value" => "zzz" }, "actual" => "abc", "observed_at" => "header:x-build")
      expect(assertion_failure({ "id" => "h", "type" => "header", "name" => "x-nope", "op" => "exists" }).fields).to include("actual" => nil)
    end

    describe "json" do
      def json_assertion(path, op, value = nil)
        { "id" => "j", "type" => "json", "path" => path, "op" => op }.merge(value.nil? ? {} : { "value" => value })
      end

      {
        [ "$.state", "equals", "ok" ] => true, [ "$.state", "equals", "bad" ] => false,
        [ "$.state", "not_equals", "bad" ] => true, [ "$.state", "not_equals", "ok" ] => false,
        [ "$.state", "exists" ] => true, [ "$.nope", "exists" ] => false,
        [ "$.nope", "missing" ] => true, [ "$.state", "missing" ] => false,
        [ "$.name", "contains", "yru" ] => true, [ "$.name", "contains", "zzz" ] => false,
        [ "$.items", "contains", 2 ] => true, [ "$.items", "contains", 9 ] => false,
        [ "$.items", "length_equals", 3 ] => true, [ "$.items", "length_equals", 2 ] => false,
        [ "$.items", "length_at_least", 3 ] => true, [ "$.items", "length_at_least", 4 ] => false,
        [ "$.items", "length_greater_than", 2 ] => true, [ "$.items", "length_greater_than", 3 ] => false,
        [ "$.items", "length_at_most", 3 ] => true, [ "$.items", "length_at_most", 2 ] => false,
        [ "$.items", "length_less_than", 4 ] => true, [ "$.items", "length_less_than", 3 ] => false,
        [ "$.count", "number_equals", 7 ] => true, [ "$.count", "number_equals", 8 ] => false,
        [ "$.count", "number_at_least", 7 ] => true, [ "$.count", "number_at_least", 8 ] => false,
        [ "$.count", "number_greater_than", 6 ] => true, [ "$.count", "number_greater_than", 7 ] => false,
        [ "$.count", "number_at_most", 7 ] => true, [ "$.count", "number_at_most", 6 ] => false,
        [ "$.count", "number_less_than", 8 ] => true, [ "$.count", "number_less_than", 7 ] => false,
        [ "$.items[1]", "equals", 2 ] => true, [ "$['name']", "equals", "syrus" ] => true,
        [ "$.flag", "equals", true ] => true
      }.each do |(path, op, value), passes|
        it "#{path} #{op} #{value.inspect} #{passes ? 'passes' : 'fails'}" do
          result = assertion_failure(json_assertion(path, op, value))
          expect(result.outcome).to eq(passes ? "passed" : "assertion_failed")
          expect(result.fields).to include("assertion" => "j", "observed_at" => "body:#{path}") unless passes
        end
      end

      it "reports not_json for a body that is not JSON" do
        result = assertion_failure(json_assertion("$.state", "equals", "ok"), config: { "path" => "/text" })

        expect(result.fields).to eq("assertion" => "j", "expected" => { "op" => "equals", "value" => "ok" }, "actual" => "not_json", "observed_at" => "body")
      end

      it "treats an unknown operator as a setup failure, not a failed check" do
        result = assertion_failure(json_assertion("$.state", "matches", "o.*"))

        expect(result).to have_attributes(outcome: "setup_failed", fields: { "subject" => "assertion:j" })
      end
    end

    it "json_schema passes a matching body and reports the first violation" do
      schema = { "type" => "object", "required" => [ "state", "items" ], "properties" => { "state" => { "type" => "string", "enum" => [ "ok" ] }, "items" => { "type" => "array", "items" => { "type" => "integer" }, "minItems" => 3 } } }
      expect(assertion_failure({ "id" => "s", "type" => "json_schema", "schema" => schema }).outcome).to eq("passed")

      failing = schema.merge("properties" => schema["properties"].merge("state" => { "type" => "integer" }))
      expect(assertion_failure({ "id" => "s", "type" => "json_schema", "schema" => failing }).fields)
        .to eq("assertion" => "s", "expected" => "matches_schema", "actual" => { "path" => "$.state", "keyword" => "type" }, "observed_at" => "body")
      expect(assertion_failure({ "id" => "s", "type" => "json_schema", "schema" => { "required" => [ "missing" ] } }).fields["actual"]).to eq("path" => "$.missing", "keyword" => "required")
    end

    it "json_schema is a setup failure for a keyword outside the supported subset" do
      result = assertion_failure({ "id" => "s", "type" => "json_schema", "schema" => { "type" => "object", "properties" => { "state" => { "pattern" => "^o" } } } })

      expect(result).to have_attributes(outcome: "setup_failed", fields: { "subject" => "assertion:s" })
    end

    it "body_contains checks a literal string" do
      expect(assertion_failure({ "id" => "b", "type" => "body_contains", "value" => "hello" }, config: { "path" => "/text" }).outcome).to eq("passed")
      expect(assertion_failure({ "id" => "b", "type" => "body_contains", "value" => "bye" }, config: { "path" => "/text" }).fields)
        .to eq("assertion" => "b", "expected" => { "op" => "contains", "value" => "bye" }, "actual" => false, "observed_at" => "body")
    end

    it "latency fails a response slower than its bound" do
      result = assertion_failure({ "id" => "l", "type" => "latency", "max_ms" => 1 }, config: { "path" => "/delayed", "timeout_ms" => 5_000 })

      expect(result.outcome).to eq("assertion_failed")
      expect(result.fields).to include("assertion" => "l", "expected" => { "max_ms" => 1 }, "observed_at" => "latency")
      expect(result.fields["actual"]).to be > 1
    end

    it "reports the first failing assertion and keeps its evidence" do
      run = run_steps(http("one", {}, assertions: [
        { "id" => "a", "type" => "status", "op" => "equals", "value" => 200 },
        { "id" => "b", "type" => "status", "op" => "equals", "value" => 500 },
        { "id" => "c", "type" => "status", "op" => "equals", "value" => 501 }
      ]))

      expect(result_of(run, "one").fields["assertion"]).to eq("b")
      expect(result_of(run, "one").artifacts.map(&:kind)).to eq(%w[request_body response_body])
    end

    it "is a setup failure for an assertion type the runner does not know" do
      result = assertion_failure({ "id" => "x", "type" => "no_such_assertion" })

      expect(result).to have_attributes(outcome: "setup_failed", fields: { "subject" => "assertion:x" })
    end
  end

  describe "extract and variables" do
    it "keeps extracted values for later steps" do
      run = run_steps(
        http("create", { "method" => "POST", "path" => "/created" }, extracts: [
          { "name" => "record_id", "source" => "json", "path" => "$.id" },
          { "name" => "code", "source" => "status" },
          { "name" => "raw", "source" => "body" }
        ]),
        http("read", { "path" => "/records/{{record_id}}" }, assertions: [ { "id" => "found", "type" => "json", "path" => "$.state", "op" => "equals", "value" => "found" } ])
      )

      expect(run).to be_passed
      expect(stub.requests.map(&:path)).to eq(%w[/created /records/rec-42])
    end

    it "extracts a header into a variable" do
      run = run_steps(
        http("one", {}, extracts: [ { "name" => "build", "source" => "header", "path" => "X-Build" } ]),
        http("two", { "path" => "/records/{{build}}" })
      )

      expect(run).to be_passed
      expect(stub.requests.last.path).to eq("/records/abc")
    end

    it "substitutes variables the definition declares" do
      run_steps(http("one", { "path" => "/records/{{id}}" }), variables: { "id" => "rec-42" })

      expect(stub.requests.first.path).to eq("/records/rec-42")
    end

    it "does not extract from a step that failed" do
      run = run_steps(
        http("create", { "path" => "/created" }, assertions: [ { "id" => "ok", "type" => "status", "op" => "equals", "value" => 200 } ], extracts: [ { "name" => "record_id", "source" => "json", "path" => "$.id" } ]),
        http("read", { "path" => "/records/{{record_id}}" })
      )

      expect(result_of(run, "create").outcome).to eq("assertion_failed")
      expect(result_of(run, "read")).to have_attributes(outcome: "skipped", fields: { "reason" => "earlier_step_failed" })
    end

    it "is setup_failed, naming the variable, when an extract finds no value" do
      run = run_steps(http("one", {}, extracts: [ { "name" => "gone", "source" => "json", "path" => "$.nope" } ]))

      expect(result_of(run, "one")).to have_attributes(outcome: "setup_failed", fields: { "subject" => "variable:gone" })
    end

    it "is setup_failed, naming the variable, when a template has no value" do
      run = run_steps(http("one", { "path" => "/records/{{nobody}}" }))

      expect(result_of(run, "one")).to have_attributes(outcome: "setup_failed", fields: { "subject" => "variable:nobody" })
      expect(stub.requests).to be_empty
    end
  end

  describe "email" do
    def email_step(assertions: [], extracts: [])
      { "id" => "mail", "type" => "email", "config" => { "inbox" => "qa@example.com", "match" => { "subject_contains" => "Welcome", "from" => "robot@example.com" }, "timeout_ms" => 2_000 }, "assertions" => assertions, "extracts" => extracts }
    end

    it "waits for a matching message and exposes its JSON, body and links" do
      run = run_steps(email_step(
        assertions: [
          { "id" => "kind", "type" => "json", "path" => "$.metadata.kind", "op" => "equals", "value" => "welcome" },
          { "id" => "copy", "type" => "body_contains", "value" => "Open https://" }
        ],
        extracts: [ { "name" => "link_list", "source" => "links" } ]
      ))

      expect(run).to be_passed
      result = result_of(run, "mail")
      expect(result).to have_attributes(outcome: "passed")
      expect(JSON.parse(result.artifacts.first.content)).to include("links" => [ "https://example.com/confirm" ])
    end

    it "times out with a structured last state when no message matches" do
      step = email_step
      step["config"]["match"]["subject_contains"] = "Never"
      step["config"]["timeout_ms"] = 150
      result = result_of(run_steps(step), "mail")

      expect(result).to have_attributes(outcome: "timeout")
      expect(result.fields).to include("deadline" => 150, "last_state" => { "state" => "no_matching_message", "count" => 1 })
    end

    it "cancels and classifies an inbox response that exceeds the body limit" do
      script = <<~JS
        import { email } from "#{Rails.root.join('plugins/monitors/runner/lib/steps/email.mjs')}";
        let pulled = 0, cancelled = false;
        const body = new ReadableStream({
          pull(controller) { pulled += 1; controller.enqueue(new Uint8Array(1024 * 1024).fill(97)); },
          cancel() { cancelled = true; },
        }, { highWaterMark: 0 });
        const context = {
          vars: {}, target: { base_url: "http://mail.test", allowed_hosts: ["mail.test"] },
          fetch: async () => new Response(body, { status: 200 }), sleep: async () => {},
        };
        const out = await email.observe({ config: { inbox: "qa@example.com", timeout_ms: 1000 } }, context);
        console.log(JSON.stringify({ pulled, cancelled, failure: out.failure }));
      JS
      output, status = Open3.capture2("node", "--input-type=module", "-e", script)

      expect(status).to be_success
      expect(JSON.parse(output)).to eq(
        "pulled" => 5,
        "cancelled" => true,
        "failure" => { "outcome" => "setup_failed", "fields" => { "subject" => "response_body:too_large" } }
      )
    end

    it "caps the artifact for a large message before retaining it" do
      script = <<~JS
        import { email } from "#{Rails.root.join('plugins/monitors/runner/lib/steps/email.mjs')}";
        const message = { from: "robot@example.com", subject: "Welcome", body: "x".repeat(2 * 1024 * 1024) };
        const context = {
          vars: {}, target: { base_url: "http://mail.test", allowed_hosts: ["mail.test"] },
          fetch: async () => new Response(JSON.stringify({ messages: [message] }), { status: 200 }), sleep: async () => {},
        };
        const out = await email.observe({ config: { inbox: "qa@example.com", timeout_ms: 1000 } }, context);
        console.log(JSON.stringify({ bodyLength: out.result.body.length, artifactBytes: Buffer.byteLength(out.artifacts[0].content), artifact: JSON.parse(out.artifacts[0].content) }));
      JS
      output, status = Open3.capture2("node", "--input-type=module", "-e", script)
      result = JSON.parse(output)

      expect(status).to be_success
      expect(result).to include("bodyLength" => 2 * 1024 * 1024)
      expect(result["artifactBytes"]).to be <= 1024 * 1024
      expect(result["artifact"]).to include("truncated" => true)
    end
  end

  describe "tcp and tls" do
    it "connects to a local TCP fixture and classifies a refused connection at the source" do
      server = TCPServer.new("127.0.0.1", 0)
      thread = Thread.new { server.accept.close }
      target.allowed_hosts = [ "127.0.0.1:#{server.addr[1]}" ]
      target.save!
      step = { "id" => "port", "type" => "tcp", "config" => { "host" => "127.0.0.1", "port" => server.addr[1], "timeout_ms" => 1_000 }, "assertions" => [], "extracts" => [] }
      expect(run_steps(step)).to be_passed
      thread.join
      port = server.addr[1]
      server.close

      refused = result_of(run_steps(step), "port")
      expect(refused).to have_attributes(outcome: "unreachable", fields: { "host" => "127.0.0.1:#{port}", "error_class" => "ECONNREFUSED" })
    ensure
      server&.close unless server&.closed?
      thread&.kill
    end

    it "reads a local TLS certificate and applies cert_expiry" do
      key = OpenSSL::PKey::RSA.new(2048)
      cert = OpenSSL::X509::Certificate.new
      cert.serial = 1
      cert.version = 2
      cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=localhost")
      cert.public_key = key.public_key
      cert.not_before = Time.current - 1.hour
      cert.not_after = Time.current + 20.days
      cert.sign(key, OpenSSL::Digest::SHA256.new)
      tcp_server = TCPServer.new("127.0.0.1", 0)
      context = OpenSSL::SSL::SSLContext.new
      context.cert = cert
      context.key = key
      ssl_server = OpenSSL::SSL::SSLServer.new(tcp_server, context)
      thread = Thread.new { ssl_server.accept.close rescue OpenSSL::SSL::SSLError }
      port = tcp_server.addr[1]
      target.update!(allowed_hosts: [ "127.0.0.1:#{port}" ])
      step = { "id" => "cert", "type" => "tls", "config" => { "host" => "127.0.0.1", "port" => port, "timeout_ms" => 2_000 }, "assertions" => [ { "id" => "fresh", "type" => "cert_expiry", "min_days" => 14 } ], "extracts" => [ { "name" => "days", "source" => "expiry_days" } ] }

      expect(run_steps(step)).to be_passed
      thread.join

      thread = Thread.new { ssl_server.accept.close rescue OpenSSL::SSL::SSLError }
      step["assertions"][0]["min_days"] = 30
      failed = result_of(run_steps(step), "cert")
      expect(failed).to have_attributes(outcome: "assertion_failed")
      expect(failed.fields).to include("assertion" => "fresh", "expected" => { "min_days" => 30 }, "observed_at" => "certificate:not_after")
    ensure
      tcp_server&.close
      thread&.kill
    end
  end

  describe "response body limit" do
    it "stops reading and cancels the stream at the cap instead of buffering an endless body" do
      script = <<~JS
        import { http } from "#{Rails.root.join('plugins/monitors/runner/lib/steps/http.mjs')}";
        let pulled = 0, cancelled = false;
        const body = new ReadableStream({
          pull(controller) { pulled += 1; controller.enqueue(new Uint8Array(1024 * 1024).fill(97)); },
          cancel() { cancelled = true; },
        }, { highWaterMark: 0 });
        const context = { vars: {}, target: { base_url: "http://h.test", allowed_hosts: ["h.test"] }, fetch: async () => new Response(body, { status: 200 }) };
        const out = await http.observe({ config: { path: "/x" }, assertions: [] }, context);
        console.log(JSON.stringify({ pulled, cancelled, length: out.result.body.length }));
      JS
      output, status = Open3.capture2("node", "--input-type=module", "-e", script)
      expect(status).to be_success
      expect(JSON.parse(output)).to eq("pulled" => 4, "cancelled" => true, "length" => 4 * 1024 * 1024)
    end
  end

  describe "poll" do
    def poll(id, interval:, deadline:, assertions:, path: "/flip", **extra)
      { "id" => id, "type" => "poll", "config" => { "step" => { "type" => "http", "config" => { "method" => "GET", "path" => path, "timeout_ms" => 2_000 } }, "interval_ms" => interval, "deadline_ms" => deadline }, "assertions" => assertions, "extracts" => [] }.merge(extra.stringify_keys)
    end

    let(:done) { [ { "id" => "done", "type" => "json", "path" => "$.state", "op" => "equals", "value" => "done" } ] }

    it "repeats the step until its assertions pass" do
      run = run_steps(poll("wait_done", interval: 100, deadline: 5_000, assertions: done))

      expect(run).to be_passed
      expect(stub.requests.size).to eq(3)
    end

    it "times out with its deadline and the last state seen" do
      run = run_steps(poll("never", interval: 100, deadline: 1_000, path: "/health", assertions: [ { "id" => "s", "type" => "json", "path" => "$.state", "op" => "equals", "value" => "never" } ]))

      result = result_of(run, "never")
      expect(result.outcome).to eq("timeout")
      expect(result.fields).to eq("deadline" => 1_000, "last_state" => { "state" => "assertion_failed", "assertion" => "s", "actual" => "ok" })
      expect(stub.requests.size).to be > 1
    end

    it "records an unreachable last state when the upstream never answers" do
      run = run_steps(poll("never", interval: 100, deadline: 500, path: "/slow", assertions: [ { "id" => "s", "type" => "status", "op" => "equals", "value" => 200 } ]).tap { |step| step["config"]["step"]["config"]["timeout_ms"] = 100 })

      expect(result_of(run, "never").fields["last_state"]).to eq("state" => "timeout", "deadline" => 100, "last_state" => { "state" => "no_response" })
    end

    it "bounds an attempt by the poll deadline when the inner timeout is longer" do
      step = poll("never", interval: 100, deadline: 500, path: "/slow", assertions: [ { "id" => "s", "type" => "status", "op" => "equals", "value" => 200 } ])
      step["config"]["step"]["config"]["timeout_ms"] = 30_000
      run = run_steps(step)

      expect(result_of(run, "never").fields.fetch("last_state")).to include("state" => "timeout", "deadline" => be_between(1, 500))
      expect(result_of(run, "never")).to have_attributes(outcome: "timeout")
      expect(result_of(run, "never").fields["deadline"]).to eq(500)
    end

    it "stops at once on a setup failure" do
      run = run_steps(poll("bad", interval: 100, deadline: 5_000, path: "/x/{{nope}}", assertions: done))

      expect(result_of(run, "bad")).to have_attributes(outcome: "setup_failed", fields: { "subject" => "variable:nope" })
      expect(stub.requests).to be_empty
    end

    it "extracts from the attempt that passed" do
      run = run_steps(
        poll("p", interval: 100, deadline: 5_000, assertions: done, extracts: [ { "name" => "final", "source" => "json", "path" => "$.state" } ]),
        http("after", { "path" => "/records/{{final}}" })
      )

      expect(run).to be_passed
      expect(stub.requests.last.path).to eq("/records/done")
    end
  end

  describe "wait" do
    it "pauses for the duration and passes" do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      run = run_steps({ "id" => "w", "type" => "wait", "config" => { "duration_ms" => 300 }, "assertions" => [ { "id" => "l", "type" => "latency", "max_ms" => 5_000 } ], "extracts" => [] })

      expect(run).to be_passed
      expect(result_of(run, "w").duration_ms).to be >= 290
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be >= 0.3
    end
  end

  describe "skipping" do
    it "skips a disabled step, never passing it, and still runs the next" do
      run = run_steps(
        http("off", { "path" => "/boom" }, assertions: [ { "id" => "ok", "type" => "status", "op" => "equals", "value" => 200 } ], "enabled" => false, "disabled_reason" => "flaky"),
        http("on")
      )

      expect(run).to be_passed
      expect(result_of(run, "off")).to have_attributes(outcome: "skipped", fields: { "reason" => "step_disabled" })
      expect(stub.requests.map(&:path)).to eq(%w[/health])
    end

    it "skips the later steps after a failure and still runs teardown" do
      run = run_steps(
        http("bad", { "path" => "/boom" }, assertions: [ { "id" => "ok", "type" => "status", "op" => "equals", "value" => 200 } ]),
        http("never"),
        teardown: [ http("cleanup", { "method" => "POST", "path" => "/created" }) ]
      )

      expect(run).to be_failed
      expect(result_of(run, "never")).to have_attributes(outcome: "skipped", fields: { "reason" => "earlier_step_failed" })
      expect(result_of(run, "cleanup").outcome).to eq("passed")
    end
  end

  describe "redaction" do
    let(:secret) { "tok-9f8e7d6c5b4a" }

    def stored_text(run)
      run.step_results.map { |result| [ result.fields.to_json, result.artifacts.map { |artifact| artifact.content.to_s } ] }.flatten.join("\n")
    end

    it "keeps the credential out of every stored result and artifact, even when the upstream echoes it" do
      store_credential(secret)
      run = run_steps(
        http("one", { "path" => "/leak", "credential" => "api" }, assertions: [ { "id" => "echoed", "type" => "json", "path" => "$.echoed", "op" => "equals", "value" => "nothing" } ]),
        http("two", { "path" => "/echo", "credential" => "api", "headers" => { "x-copy" => secret } })
      )

      stored = stored_text(run)
      expect(stored).not_to include(secret)
      expect(stored).to include("[REDACTED]")
      expect(result_of(run, "one").outcome).to eq("assertion_failed")
      expect(stored).not_to include("Bearer #{secret}")
    end

    it "redacts basic credentials and the header they are sent in" do
      store_credential({ username: "bot", password: "pw-123456" }.to_json)
      run = run_steps(http("one", { "path" => "/echo", "credential" => "api" }, assertions: [ { "id" => "x", "type" => "body_contains", "value" => "zzz" } ]))

      expect(stored_text(run)).not_to include("pw-123456", Base64.strict_encode64("bot:pw-123456"))
    end

    it "keeps the credential name readable in an auth_failed result" do
      store_credential(secret)
      run = run_steps(http("one", { "path" => "/denied", "credential" => "api" }))

      expect(result_of(run, "one").fields).to eq("credential" => "api")
    end
  end
end
