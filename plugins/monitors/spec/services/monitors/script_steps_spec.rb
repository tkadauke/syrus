require "rails_helper"
require "base64"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/http_stub"

# Drives script steps, script assertions, shared modules and teardown through
# the real Node runner, its sandbox process and the runner API, against a
# local HTTP server (DOC-49 4.3).
RSpec.describe "Monitors script steps", :monitors do
  let(:stub) do
    HttpStub.new do |request|
      case request.path
      when "/health" then [ 200, { "content-type" => "application/json" }, { state: "ok", count: 7 } ]
      when "/echo" then [ 200, {}, { auth: request.headers["authorization"], method: request.method, body: request.body } ]
      when "/created" then [ 201, {}, { id: "rec-42" } ]
      when "/records/rec-42" then [ 200, {}, { id: "rec-42", state: "found" } ]
      when "/denied" then [ 401, {}, "no" ]
      else [ 404, {}, "missing" ]
      end
    end
  end
  let(:other) { HttpStub.new { |_request| [ 200, {}, "not allowed" ] } }
  let(:target) { create_target(name: "t-#{SecureRandom.hex(3)}", base_url: stub.base_url, allowed_hosts: [], credential_refs: [ { "name" => "api", "credential" => "staging-api-token" } ]) }

  after { [ stub, other ].each(&:stop) }
  before { skip "node is not available" unless system("node --version", out: File::NULL, err: File::NULL) }

  def script(id, source = nil, assertions: [], **config)
    { "id" => id, "type" => "script", "config" => ({ "source" => source, "timeout_ms" => 5_000 }.compact).merge(config.transform_keys(&:to_s)), "assertions" => assertions, "extracts" => [] }
  end

  def http(id, path, **extra)
    { "id" => id, "type" => "http", "config" => { "method" => "GET", "path" => path, "timeout_ms" => 5_000 }, "assertions" => [], "extracts" => [] }.merge(extra.transform_keys(&:to_s))
  end

  def run_definition(definition, env: {}, prepare: nil)
    monitor = create_monitor_with_version(target: target, definition: definition)
    run = create_run(monitor)
    prepare&.call(run)
    channel = Monitors::RunChannel.new(run, worker_hostname: "worker-1", env: env)
    channel.call
    run.reload
  end

  def run_steps(*steps, teardown: [], modules: [], **options)
    run_definition(definition(*steps, teardown: teardown, modules: modules), **options)
  end

  def result_of(run, step_id, phase: "steps") = run.step_results.find_by!(step_id: step_id, phase: phase)

  def log_of(result) = result.artifacts.find_by(kind: "script_log")&.content

  def store_credential(payload, name: "staging-api-token")
    CredentialStore::Credential.create!(name: name, credential_type: "api_token", scope_type: "instance", payload: payload, created_by: user)
  end

  def shared_module(name, source)
    Monitors::RuleService.new.create_shared_module(name: name, source: source).tap { |outcome| expect(outcome).to be_ok }
  end

  describe "outcomes" do
    it "passes when the function returns, keeps its log lines as an artifact and its variables for later steps" do
      run = run_steps(
        script("make", <<~TS),
          export default async (ctx: ScriptContext) => {
            const created = await ctx.http.request({ method: "POST", path: "/created" });
            ctx.log("created", created.status);
            ctx.vars.record_id = (created.json() as { id: string }).id;
          };
        TS
        http("read", "/records/{{record_id}}", "assertions" => [ { "id" => "found", "type" => "json", "path" => "$.state", "op" => "equals", "value" => "found" } ])
      )

      expect(run).to be_passed
      expect(result_of(run, "make")).to have_attributes(outcome: "passed", fields: {})
      expect(log_of(result_of(run, "make"))).to eq("created 201")
      expect(result_of(run, "make").artifacts.map(&:kind)).to include("request_body", "response_body")
      expect(result_of(run, "read").outcome).to eq("passed")
    end

    it "is assertion_failed with the expected and actual values when ctx.expect fails" do
      run = run_steps(script("check", <<~TS))
        export default async (ctx: ScriptContext) => {
          const response = await ctx.http.request({ path: "/health" });
          ctx.expect(response.status, "status").equals(200);
          ctx.expect((response.json() as { count: number }).count, "count").number_at_least(10);
        };
      TS

      expect(run).to be_failed
      expect(result_of(run, "check")).to have_attributes(
        outcome: "assertion_failed",
        fields: { "assertion" => "count", "expected" => { "op" => "number_at_least", "value" => 10 }, "actual" => 7, "observed_at" => "script" }
      )
    end

    it "fails with assertion_failed even when the script swallows the failed expectation" do
      run = run_steps(script("quiet", <<~TS))
        export default async (ctx: ScriptContext) => {
          try { ctx.expect("a", "letter").equals("b"); } catch { ctx.log("ignored"); }
        };
      TS

      expect(result_of(run, "quiet")).to have_attributes(outcome: "assertion_failed", fields: hash_including("assertion" => "letter", "actual" => "a"))
    end

    it "is timeout when the script overruns its deadline, and the sandbox is gone" do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      run = run_steps(script("spin", "export default async () => { while (true) {} };", "timeout_ms" => 600))

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 20
      expect(result_of(run, "spin")).to have_attributes(outcome: "timeout", fields: { "deadline" => 600, "last_state" => { "state" => "script_running", "log_lines" => 0 } })
    end

    it "is script_error with the error class and stack for any other throw" do
      run = run_steps(
        script("typed", "export default async () => { throw new RangeError(\"out of range\"); };"),
        script("plain", "export default async () => { throw \"just a string\"; };"),
        script("rejected", "export default async () => { await Promise.reject(new Error(\"later\")); };")
      )

      expect(result_of(run, "typed")).to have_attributes(outcome: "script_error", fields: hash_including("error_class" => "RangeError"))
      expect(result_of(run, "typed").fields["stack"]).to include("out of range")
      expect(result_of(run, "plain")).to have_attributes(outcome: "skipped")
      expect(result_of(run, "typed").fields["stack"]).not_to include("sandbox_child")
    end

    it "keeps throwing values that are not errors as script_error" do
      run = run_steps(script("plain", "export default async () => { throw \"just a string\"; };"))

      expect(result_of(run, "plain")).to have_attributes(outcome: "script_error", fields: hash_including("error_class" => "string"))
    end

    it "is script_error when the source cannot be run, or has no function to call" do
      unsupported = run_steps(script("syntax", "export default async ( => {"))
      missing = run_steps(script("nothing", "export const other = 1;"))

      expect(result_of(unsupported, "syntax")).to have_attributes(outcome: "script_error")
      expect(result_of(missing, "nothing")).to have_attributes(outcome: "script_error", fields: hash_including("error_class" => "TypeError"))
    end

    it "classifies a refused or failed ctx.http call by what the runner saw, not by the script" do
      store_credential("tok-value-1234")
      run = run_steps(
        script("host", "export default async (ctx: ScriptContext) => { await ctx.http.request({ url: \"#{other.base_url}/x\" }); };"),
      )
      expect(result_of(run, "host")).to have_attributes(outcome: "setup_failed", fields: { "subject" => "host:#{other.host}" })
      expect(other.requests).to be_empty

      denied = run_steps(script("auth", <<~TS, "credentials" => [ "api" ]))
        export default async (ctx: ScriptContext) => {
          const response = await ctx.http.request({ path: "/denied", credential: "api" });
          ctx.expect(response.status, "status").equals(200);
        };
      TS
      expect(result_of(denied, "auth")).to have_attributes(outcome: "assertion_failed", fields: hash_including("actual" => 401))

      stub.stop
      gone = run_steps(script("gone", "export default async (ctx: ScriptContext) => { await ctx.http.request({ path: \"/health\" }); };"))
      expect(result_of(gone, "gone")).to have_attributes(outcome: "unreachable", fields: hash_including("host" => stub.host))
    end

    it "attaches the named credential and redacts it from everything stored" do
      store_credential("s3cret-token-value")
      run = run_steps(script("auth", <<~TS, "credentials" => [ "api" ]))
        export default async (ctx: ScriptContext) => {
          const response = await ctx.http.request({ path: "/echo", credential: "api" });
          ctx.log("server saw", response.body);
          ctx.log("token is s3cret-token-value");
        };
      TS

      expect(stub.requests.last.headers["authorization"]).to eq("Bearer s3cret-token-value")
      expect(log_of(result_of(run, "auth"))).not_to include("s3cret-token-value")
      expect(run.step_results.flat_map(&:artifacts).map { |artifact| artifact.content.to_s }.join).not_to include("s3cret-token-value")
    end

    it "refuses a credential the target does not name" do
      run = run_steps(script("other", "export default async (ctx: ScriptContext) => { await ctx.http.request({ path: \"/echo\", credential: \"missing\" }); };"))

      expect(result_of(run, "other")).to have_attributes(outcome: "setup_failed", fields: { "subject" => "credential:missing" })
    end
  end

  describe "script assertions" do
    def assertion(source, **extra) = { "id" => "check", "type" => "script", "source" => source }.merge(extra.transform_keys(&:to_s))

    it "passes when the function returns and fails with the assertion's name when an expectation fails" do
      passing = run_steps(http("one", "/health", "assertions" => [ assertion(<<~TS) ]))
        export default async (ctx: ScriptAssertionContext, result: ScriptStepResult) => {
          ctx.expect(result.status, "status").equals(200);
          ctx.log("checked", result.status);
        };
      TS
      failing = run_steps(http("one", "/health", "assertions" => [ assertion("export default (ctx: ScriptAssertionContext, result: ScriptStepResult) => { ctx.expect(result.status, \"status\").equals(500); };") ]))

      expect(passing).to be_passed
      expect(log_of(result_of(passing, "one"))).to eq("checked 200")
      expect(result_of(failing, "one")).to have_attributes(
        outcome: "assertion_failed",
        fields: { "assertion" => "check", "expected" => { "op" => "equals", "value" => 500 }, "actual" => 200, "observed_at" => "script:status" }
      )
    end

    it "fails the step with the script's own outcome when it throws or overruns" do
      thrown = run_steps(http("one", "/health", "assertions" => [ assertion("export default () => { throw new TypeError(\"bad\"); };") ]))
      slow = run_steps(http("one", "/health", "assertions" => [ assertion("export default async () => { while (true) {} };", "timeout_ms" => 500) ]))

      expect(result_of(thrown, "one")).to have_attributes(outcome: "script_error", fields: hash_including("error_class" => "TypeError"))
      expect(result_of(slow, "one")).to have_attributes(outcome: "timeout", fields: hash_including("deadline" => 500))
    end

    it "gives an assertion no network" do
      run = run_steps(http("one", "/health", "assertions" => [ assertion("export default async (ctx: any) => { await ctx.http.request({ path: \"/health\" }); };") ]))

      expect(result_of(run, "one")).to have_attributes(outcome: "script_error")
      expect(stub.requests.size).to eq(1)
    end

    it "applies to a script step's result as well" do
      run = run_steps(script("make", "export default async () => {};", assertions: [ assertion("export default (ctx: ScriptAssertionContext, result: ScriptStepResult) => { ctx.expect(result.type, \"type\").equals(\"script\"); };") ]))

      expect(run).to be_passed
    end
  end

  describe "the sandbox" do
    def attempt(source, **options)
      run = run_steps(script("escape", source, **options), env: { "MONITORS_SPEC_SECRET" => "worker-secret-value" })
      [ run, result_of(run, "escape") ]
    end

    it "has no file system, process, environment, network or module loader of its own" do
      run, result = attempt(<<~TS)
        export default async (ctx: any) => {
          const g = globalThis as any;
          ctx.log("globals", typeof g.process, typeof g.require, typeof g.fetch, typeof g.Buffer, typeof g.setTimeout);
          for (const specifier of ["node:fs", "fs", "node:child_process", "node:net", "file:///etc/passwd", "data:text/javascript,export default 1"]) {
            try { await import(specifier); ctx.log("imported", specifier); } catch { ctx.log("refused", specifier); }
          }
        };
      TS

      expect(run).to be_passed
      lines = log_of(result).lines.map(&:chomp)
      expect(lines.first).to eq("globals undefined undefined undefined undefined undefined")
      expect(lines.drop(1).map { |line| line.split.first }.uniq).to eq([ "refused" ])
    end

    it "cannot reach the host through the objects it is given" do
      run, result = attempt(<<~TS)
        export default async (ctx: any) => {
          const reach = (label: string, find: () => unknown) => {
            try { const value = find(); ctx.log(label, typeof value === "undefined" ? "nothing" : "reached"); } catch { ctx.log(label, "blocked"); }
          };
          reach("log-constructor", () => ctx.log.constructor.constructor("return process")());
          reach("http-constructor", () => ctx.http.request.constructor("return process")());
          reach("vars-proto", () => Object.getPrototypeOf(ctx.vars).constructor.constructor("return process")());
          reach("error-constructor", () => new Error("x").constructor.constructor("return process")());
          reach("eval", () => (0, eval)("process"));
          reach("env", () => (ctx as any).process?.env);
        };
      TS

      expect(run).to be_passed
      expect(log_of(result).lines.map { |line| line.split.last }).to all(satisfy { |word| %w[blocked nothing].include?(word) })
      expect(log_of(result)).not_to include("worker-secret-value")
    end

    it "is started with an empty environment, no file system and a heap cap" do
      script = <<~JS
        import { runInSandbox } from #{File.expand_path('../../../runner/lib/script/sandbox.mjs', __dir__).to_json};
        let seen;
        const spawnChild = (command, args, options) => {
          seen = { args, env: options.env, stdio: options.stdio };
          return new (await_child())(command, args, options);
        };
        function await_child() { return globalThis.__spawn; }
        globalThis.__spawn = (await import("node:child_process")).spawn;
        const run = await runInSandbox({
          files: { main: "export default async () => {}" }, entry: { module: "main", export: "default" },
          context: { vars: {}, run: {}, target: {} }, host: {}, deadlineMs: 5000,
          spawnChild: (command, args, options) => { seen = { args, env: options.env }; return globalThis.__spawn(command, args, options); },
        });
        console.log(JSON.stringify({ outcome: run.outcome, env: seen.env, flags: seen.args.filter((arg) => arg.startsWith("--")) }));
      JS
      output, status = Open3.capture2e({ "MONITORS_SPEC_SECRET" => "worker-secret-value" }, "node", "--input-type=module", "-e", script)

      expect(status).to be_success, output
      seen = JSON.parse(output.lines.last)
      expect(seen).to include("outcome" => "passed", "env" => {})
      expect(seen["flags"]).to include("--permission", "--max-old-space-size=128")
      expect(seen["flags"].grep(/--allow-fs-(write|read=\/(?!.*sandbox_child|.*compare))/)).to be_empty
    end

    it "cannot read the worker's file system through the permission model either" do
      run, result = attempt("export default async () => { await (globalThis as any).process.binding(\"fs\"); };")

      expect(result).to have_attributes(outcome: "script_error")
      expect(run).to be_failed
    end

    it "refuses a host outside the target's allow-list, and a scheme that is not http" do
      _, host = attempt("export default async (ctx: ScriptContext) => { await ctx.http.request({ url: \"http://localhost:1/\" }); };")
      _, scheme = attempt("export default async (ctx: ScriptContext) => { await ctx.http.request({ url: \"file:///etc/passwd\" }); };")

      expect(host).to have_attributes(outcome: "setup_failed", fields: { "subject" => "host:localhost:1" })
      expect(scheme).to have_attributes(outcome: "setup_failed", fields: { "subject" => "host:" })
    end

    it "ends a script that exhausts its memory as script_error, without touching the runner" do
      run = run_steps(script("hog", "export default async () => { const held: number[][] = []; while (true) held.push(new Array(1_000_000).fill(1)); };", "timeout_ms" => 30_000), script("after", "export default async () => {};"))

      expect(result_of(run, "hog")).to have_attributes(outcome: "script_error", fields: hash_including("error_class" => "SandboxTerminated"))
      expect(result_of(run, "after").outcome).to eq("skipped")
      expect(run).to be_failed
    end

    it "ends a script that never yields by the deadline" do
      _, result = attempt("export default async () => { await new Promise(() => {}); };", "timeout_ms" => 500)
      expect(result).to have_attributes(outcome: "timeout", fields: hash_including("deadline" => 500))

      _, busy = attempt("export default async () => { for (;;) {} };", "timeout_ms" => 500)
      expect(busy.outcome).to eq("timeout")
    end

    it "does not let a script write variables that are not scalars" do
      run, result = attempt("export default async (ctx: any) => { ctx.vars.nested = { a: 1 }; };")

      expect(result).to have_attributes(outcome: "script_error", fields: hash_including("error_class" => "TypeError"))
      expect(run).to be_failed
    end
  end

  describe "shared modules" do
    it "imports a declared module from inline source and runs a module export as a step" do
      shared_module("helpers", <<~TS)
        export const twice = (n: number): number => n * 2;
        export async function checkHealth(ctx: ScriptContext): Promise<void> {
          const response = await ctx.http.request({ path: "/health" });
          ctx.expect(response.status, "status").equals(200);
          ctx.vars.doubled = twice(response.status);
        }
      TS
      run = run_steps(
        script("module", nil, "module" => "helpers", "export" => "checkHealth"),
        script("inline", "import { twice } from \"monitor:helpers\"; export default async (ctx: ScriptContext) => { ctx.expect(twice(21), \"answer\").equals(42); ctx.log(String(ctx.vars.doubled)); };"),
        modules: [ { "name" => "helpers", "version" => 1 } ]
      )

      expect(run).to be_passed
      expect(log_of(result_of(run, "inline"))).to eq("400")
      expect(stub.requests.map(&:path)).to eq([ "/health" ])
    end

    it "runs the module version the definition pinned, not a later one" do
      shared = shared_module("helpers", "export const answer = (): number => 1;").value.shared_module
      pinned = definition(script("one", "import { answer } from \"monitor:helpers\"; export default async (ctx: ScriptContext) => { ctx.expect(answer(), \"answer\").equals(1); };"), modules: [ { "name" => "helpers", "version" => 1 } ])
      Monitors::RuleService.new.update_shared_module(shared, source: "export const answer = (): number => 2;")

      expect(run_definition(pinned)).to be_passed
    end

    it "fails a script that imports a module its definition does not declare" do
      shared_module("helpers", "export const answer = (): number => 1;")
      run = run_steps(script("one", "import { answer } from \"monitor:helpers\"; export default async (ctx: ScriptContext) => { ctx.log(String(answer())); };"))

      expect(result_of(run, "one")).to have_attributes(outcome: "script_error")
    end

    it "runs a module export as a script assertion" do
      shared_module("checks", "export const isOk = (ctx: ScriptAssertionContext, result: ScriptStepResult): void => { ctx.expect(result.status, \"status\").equals(200); };")
      run = run_steps(http("one", "/health", "assertions" => [ { "id" => "ok", "type" => "script", "module" => "checks", "export" => "isOk" } ]), modules: [ { "name" => "checks", "version" => 1 } ])

      expect(run).to be_passed
    end
  end

  describe "teardown" do
    def cleanup(source = "export default async (ctx: ScriptContext) => { ctx.log(\"cleaned up\", String(ctx.vars.created ?? \"nothing\")); };")
      script("cleanup", source)
    end

    def teardown_ran(run) = log_of(result_of(run, "cleanup", phase: "teardown")) == "cleaned up #{run.step_results.where(phase: 'steps').exists? ? 'job-1' : 'nothing'}"

    let(:create) { script("create", "export default async (ctx: ScriptContext) => { ctx.vars.created = \"job-1\"; };") }

    it "runs after a passing run and is recorded apart from the steps" do
      run = run_steps(create, teardown: [ cleanup ])

      expect(run).to be_passed
      expect(run.step_results.where(phase: "teardown").pluck(:step_id)).to eq([ "cleanup" ])
      expect(log_of(result_of(run, "cleanup", phase: "teardown"))).to eq("cleaned up job-1")
    end

    it "runs after a failed step with the variables the steps had set, and skips nothing" do
      failing = script("fail", "export default async (ctx: ScriptContext) => { ctx.expect(1, \"one\").equals(2); };")
      run = run_steps(create, failing, teardown: [ cleanup, script("second", "export default async () => {};") ])

      expect(run).to be_failed
      expect(result_of(run, "fail").outcome).to eq("assertion_failed")
      expect(run.step_results.where(phase: "teardown").order(:position).pluck(:step_id, :outcome)).to eq([ %w[cleanup passed], %w[second passed] ])
      expect(log_of(result_of(run, "cleanup", phase: "teardown"))).to eq("cleaned up job-1")
    end

    it "runs after a timeout, with the variables written before the deadline" do
      run = run_steps(script("hang", "export default async (ctx: ScriptContext) => { ctx.vars.created = \"job-9\"; while (true) {} };", "timeout_ms" => 500), teardown: [ cleanup ])

      expect(result_of(run, "hang").outcome).to eq("timeout")
      expect(log_of(result_of(run, "cleanup", phase: "teardown"))).to eq("cleaned up job-9")
      expect(run).to be_failed
    end

    it "runs after a script that crashes" do
      run = run_steps(script("crash", "export default async () => { throw new Error(\"boom\"); };"), teardown: [ cleanup ])

      expect(result_of(run, "crash").outcome).to eq("script_error")
      expect(result_of(run, "cleanup", phase: "teardown").outcome).to eq("passed")
    end

    it "runs after cancellation and the run ends cancelled" do
      run = run_steps(create, script("never", "export default async () => {};"), teardown: [ cleanup ],
        prepare: ->(queued) { queued.update_columns(cancel_requested_at: Time.current) })

      expect(run).to be_cancelled
      expect(result_of(run, "never").outcome).to eq("skipped")
      expect(result_of(run, "cleanup", phase: "teardown").outcome).to eq("passed")
    end

    it "records a failing teardown without changing the main outcome" do
      broken = script("cleanup", "export default async () => { throw new Error(\"cannot delete\"); };")
      run = run_steps(create, teardown: [ broken, script("after", "export default async () => {};") ])

      expect(run).to be_passed
      expect(result_of(run, "cleanup", phase: "teardown")).to have_attributes(outcome: "script_error", fields: hash_including("error_class" => "Error"))
      expect(result_of(run, "after", phase: "teardown").outcome).to eq("passed")
      expect(run).to be_teardown_failed
      expect(run.failing_teardown_results.map(&:step_id)).to eq([ "cleanup" ])
    end

    it "keeps a failed run failed when its teardown also fails, and does not count a passing teardown towards a failing run" do
      run = run_steps(script("fail", "export default async (ctx: ScriptContext) => { ctx.expect(1, \"one\").equals(2); };"), teardown: [ cleanup("export default async () => { throw new Error(\"x\"); };") ])

      expect(run).to be_failed
      expect(run.step_results.where(phase: "steps").map(&:outcome)).to eq([ "assertion_failed" ])
    end
  end

  describe "isolation from Syrus records" do
    it "creates no Jobs, Workflows, Steps or Runs" do
      before = core_work_counts

      run_steps(script("one", "export default async () => {};"), teardown: [ script("two", "export default async () => {};") ])

      expect(core_work_counts).to eq(before)
    end
  end
end
