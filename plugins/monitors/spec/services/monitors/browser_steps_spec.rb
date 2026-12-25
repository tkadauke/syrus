require "rails_helper"
require "base64"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"
require_relative "../../support/http_stub"

# Drives browser steps, the element and url assertions and ctx.page through the
# real Node runner, Playwright and the runner API, against a local fixture app
# (DOC-49 4.1, 4.2, 4.3).
RSpec.describe "Monitors browser steps", :monitors do
  def page_html = <<~HTML
    <html><body>
      <h1 id="title">Welcome</h1>
      <input id="name" value="">
      <select id="color"><option value="red">Red</option><option value="blue">Blue</option></select>
      <a id="next" href="/dashboard">Dashboard</a>
      <ul><li class="item">one</li><li class="item">two</li><li class="item">three</li></ul>
      <p id="hidden" style="display:none">secret</p>
      <img src="http://offlist.invalid/pixel.png">
      <script>console.log("page loaded"); document.title = "home"</script>
    </body></html>
  HTML

  def html_headers = { "content-type" => "text/html" }

  let(:stub) do
    HttpStub.new do |request|
      case request.path
      when "/" then [ 200, html_headers, page_html ]
      when "/dashboard" then [ 200, html_headers, "<html><body><h1>Dashboard</h1></body></html>" ]
      when "/leave" then [ 302, { "location" => "http://offlist.invalid:8099/x" }, "" ]
      when "/api/me" then [ 200, { "content-type" => "application/json" }, { auth: request.headers["authorization"] } ]
      else [ 404, {}, "missing" ]
      end
    end
  end
  let(:target) { create_target(name: "t-#{SecureRandom.hex(3)}", base_url: stub.base_url, allowed_hosts: [], credential_refs: [ { "name" => "api", "credential" => "staging-api-token" } ]) }

  after { stub.stop }
  before do
    skip "node is not available" unless system("node --version", out: File::NULL, err: File::NULL)
    probe = %(const p=require("playwright");process.exit(require("fs").existsSync(p.chromium.executablePath())?0:1))
    skip "a Playwright browser is not installed" unless system("node", "-e", probe, chdir: File.expand_path("../../../runner", __dir__), out: File::NULL, err: File::NULL)
  end

  def browser(id, actions, assertions: [], extracts: [], **config)
    { "id" => id, "type" => "browser", "config" => { "actions" => actions, "timeout_ms" => 20_000 }.merge(config.transform_keys(&:to_s)), "assertions" => assertions, "extracts" => extracts }
  end

  def script(id, source, **config)
    { "id" => id, "type" => "script", "config" => { "source" => source, "timeout_ms" => 20_000 }.merge(config.transform_keys(&:to_s)), "assertions" => [], "extracts" => [] }
  end

  def visit(path = "/") = { "action" => "visit", "path" => path }

  def run_steps(*steps, teardown: [], env: {})
    monitor = create_monitor_with_version(target: target, definition: definition(*steps, teardown: teardown))
    run = create_run(monitor)
    Monitors::RunChannel.new(run, worker_hostname: "worker-1", env: { "HOME" => Dir.home }.merge(env)).call
    run.reload
  end

  def result_of(run, step_id, phase: "steps") = run.step_results.find_by!(step_id: step_id, phase: phase)

  describe "actions" do
    it "visits, fills, selects, clicks and waits for an element" do
      run = run_steps(browser("flow", [
        visit,
        { "action" => "wait_for", "selector" => "#title" },
        { "action" => "fill", "selector" => "#name", "value" => "Ada" },
        { "action" => "select", "selector" => "#color", "value" => "blue" },
        { "action" => "click", "selector" => "#next" }
      ], assertions: [ { "id" => "on_dashboard", "type" => "url", "part" => "path", "op" => "equals", "value" => "/dashboard" } ]))

      expect(run).to be_passed
      expect(result_of(run, "flow")).to have_attributes(outcome: "passed", fields: {})
    end

    it "keeps screenshots, the console log and the network log as artifacts" do
      run = run_steps(browser("shots", [ visit, { "action" => "screenshot", "name" => "home" } ]))

      artifacts = result_of(run, "shots").artifacts
      expect(artifacts.map(&:kind)).to eq(%w[screenshot console_log network_log screenshot])
      screenshot = artifacts.first
      expect(screenshot.content_type).to eq("image/png")
      expect(screenshot.payload_blob.byteslice(0, 8)).to eq("\x89PNG\r\n\x1a\n".b)
      console = JSON.parse(artifacts.find { |artifact| artifact.kind == "console_log" }.content)
      expect(console["entries"].map { |entry| entry["text"] }).to include("page loaded")
      network = JSON.parse(artifacts.find { |artifact| artifact.kind == "network_log" }.content)
      expect(network["entries"]).to include(a_hash_including("url" => "#{stub.base_url}/", "status" => 200))
    end

    it "keeps the failing page as evidence" do
      run = run_steps(browser("shots", [ visit ], assertions: [ { "id" => "gone", "type" => "element", "selector" => "#nope", "check" => "visible" } ]))

      expect(run).to be_failed
      expect(result_of(run, "shots").artifacts.map(&:kind)).to include("screenshot", "network_log")
    end

    it "fills templates from the run variables and extracts the url and an element's text" do
      monitor = create_monitor_with_version(target: target, definition: definition(
        browser("one", [ { "action" => "visit", "path" => "{{where}}" } ], extracts: [ { "name" => "heading", "source" => "text", "path" => "#title" }, { "name" => "seen", "source" => "url" } ]),
        browser("two", [ visit("/dashboard") ], assertions: [ { "id" => "uses", "type" => "url", "part" => "full", "op" => "contains", "value" => "dashboard" } ]),
        script("three", 'export default async (ctx) => { ctx.expect(ctx.vars.heading, "heading").equals("Welcome"); ctx.expect(ctx.vars.seen, "seen").contains("127.0.0.1") }'),
        variables: { "where" => "/" }
      ))
      run = create_run(monitor)
      Monitors::RunChannel.new(run, worker_hostname: "worker-1", env: { "HOME" => Dir.home }).call

      expect(run.reload).to be_passed
    end

    it "sends the step's credential with its requests" do
      CredentialStore::Credential.create!(name: "staging-api-token", credential_type: "api_token", scope_type: "instance", payload: { "token" => "tok-browser-1234" }, created_by: user)
      run = run_steps(browser("auth", [ visit("/api/me") ], credential: "api", assertions: [ { "id" => "echoed", "type" => "element", "selector" => "body", "check" => "text", "op" => "contains", "value" => "Bearer" } ]))

      expect(run).to be_passed
      expect(stub.requests.last.headers["authorization"]).to start_with("Bearer")
      expect(result_of(run, "auth").artifacts.map(&:content).compact.join).not_to include("tok-browser-1234")
    end
  end

  describe "element assertions" do
    def element(check, selector, **extra) = { "id" => "e", "type" => "element", "selector" => selector, "check" => check }.merge(extra.transform_keys(&:to_s))

    def check(assertion) = result_of(run_steps(browser("b", [ visit ], assertions: [ assertion ])), "b")

    it "holds for a visible element, a hidden element, text and a count" do
      assertions = [
        element("visible", "#title"),
        element("hidden", "#hidden"),
        element("hidden", "#absent"),
        element("text", "#title", op: "equals", value: "Welcome"),
        element("text", "#title", op: "contains", value: "Welc"),
        element("count", ".item", op: "number_equals", value: 3),
        element("count", ".item", op: "number_at_least", value: 2),
        element("count", "#absent", op: "number_equals", value: 0)
      ]

      expect(check_all(assertions)).to be_passed
    end

    def check_all(assertions) = run_steps(browser("b", [ visit ], assertions: assertions.each_with_index.map { |assertion, index| assertion.merge("id" => "a#{index}") }))

    it "fails a missing element as not visible, with the typed fields" do
      expect(check(element("visible", "#absent"))).to have_attributes(outcome: "assertion_failed", fields: a_hash_including("assertion" => "e", "expected" => "visible", "actual" => "not_visible", "observed_at" => "element:#absent"))
    end

    it "fails a visible element that should be hidden" do
      expect(check(element("hidden", "#title"))).to have_attributes(outcome: "assertion_failed", fields: a_hash_including("expected" => "hidden", "actual" => "visible"))
    end

    it "fails wrong text with the expected and actual text" do
      expect(check(element("text", "#title", op: "equals", value: "Goodbye"))).to have_attributes(
        outcome: "assertion_failed",
        fields: a_hash_including("expected" => { "op" => "equals", "value" => "Goodbye" }, "actual" => "Welcome", "observed_at" => "element:#title:text")
      )
    end

    it "fails the text of an element that is not there with no actual value" do
      expect(check(element("text", "#absent", op: "contains", value: "x")).fields).to include("actual" => nil)
    end

    it "fails a wrong count with the count it saw" do
      expect(check(element("count", ".item", op: "number_equals", value: 2))).to have_attributes(
        outcome: "assertion_failed", fields: a_hash_including("actual" => 3, "observed_at" => "element:.item:count")
      )
    end
  end

  describe "url assertions" do
    it "checks the path and the full url, and fails with both values" do
      run = run_steps(browser("b", [ visit ], assertions: [
        { "id" => "p", "type" => "url", "part" => "path", "op" => "equals", "value" => "/" },
        { "id" => "f", "type" => "url", "part" => "full", "op" => "equals", "value" => "#{stub.base_url}/" }
      ]))
      expect(run).to be_passed

      failed = result_of(run_steps(browser("b", [ visit ], assertions: [ { "id" => "p", "type" => "url", "part" => "path", "op" => "equals", "value" => "/dashboard" } ])), "b")
      expect(failed).to have_attributes(outcome: "assertion_failed", fields: a_hash_including("assertion" => "p", "expected" => { "op" => "equals", "value" => "/dashboard" }, "actual" => "/", "observed_at" => "url:path"))
    end
  end

  describe "outcomes" do
    it "times out waiting for an element, naming the action" do
      result = result_of(run_steps(browser("b", [ visit, { "action" => "wait_for", "selector" => "#absent" } ], timeout_ms: 1_500)), "b")

      expect(result).to have_attributes(outcome: "timeout", fields: { "deadline" => 1_500, "last_state" => { "state" => "browser_action", "action" => "wait_for", "selector" => "#absent" } })
    end

    it "is unreachable when the host refuses the connection" do
      closed = TCPServer.new("127.0.0.1", 0)
      port = closed.addr[1]
      closed.close
      target.update!(allowed_hosts: [ "127.0.0.1:#{port}" ])
      result = result_of(run_steps(browser("b", [ { "action" => "visit", "url" => "http://127.0.0.1:#{port}/" } ])), "b")

      expect(result).to have_attributes(outcome: "unreachable", fields: a_hash_including("host" => "127.0.0.1:#{port}"))
    end
  end

  describe "the allow-list" do
    it "refuses a visit to a host outside it before the browser sees it" do
      result = result_of(run_steps(browser("b", [ { "action" => "visit", "url" => "http://offlist.invalid/" } ])), "b")

      expect(result).to have_attributes(outcome: "setup_failed", fields: { "subject" => "host:offlist.invalid" })
    end

    it "refuses a redirect that leaves it" do
      result = result_of(run_steps(browser("b", [ visit("/leave") ])), "b")

      expect(result).to have_attributes(outcome: "setup_failed", fields: { "subject" => "host:offlist.invalid:8099" })
    end

    it "blocks a sub-request to a host outside it and records it in the network log" do
      run = run_steps(browser("b", [ visit ]))

      expect(run).to be_passed
      network = JSON.parse(result_of(run, "b").artifacts.find { |artifact| artifact.kind == "network_log" }.content)
      expect(network["entries"]).to include(a_hash_including("url" => "http://offlist.invalid/pixel.png", "blocked" => true))
    end
  end

  describe "ctx.page" do
    it "drives the same page from a script" do
      run = run_steps(
        browser("first", [ visit ]),
        script("second", <<~TS)
          export default async function (ctx: ScriptContext) {
            const page = ctx.page!;
            ctx.expect(await page.text("#title"), "title").equals("Welcome");
            ctx.expect(await page.count(".item"), "items").number_equals(3);
            ctx.expect(await page.isVisible("#hidden"), "hidden").equals(false);
            await page.fill("#name", "Ada");
            await page.select("#color", "blue");
            await page.click("#next");
            await page.waitFor("h1");
            ctx.expect(await page.url(), "url").contains("/dashboard");
            await page.goto("/");
            await page.screenshot();
          }
        TS
      )

      expect(run).to be_passed
      expect(result_of(run, "second").artifacts.map(&:kind)).to include("screenshot", "network_log")
    end

    it "is null for a monitor without a browser step" do
      run = run_steps(script("only", 'export default async (ctx) => { ctx.expect(ctx.page, "page").equals(null) }'))

      expect(run).to be_passed
    end

    it "fails the step with the typed outcome when the script leaves the allow-list" do
      run = run_steps(browser("first", [ visit ]), script("second", 'export default async (ctx) => { await ctx.page!.goto("http://offlist.invalid/") }'))

      expect(result_of(run, "second")).to have_attributes(outcome: "setup_failed", fields: { "subject" => "host:offlist.invalid" })
    end

    it "times out a wait inside the script's own deadline" do
      run = run_steps(browser("first", [ visit ]), script("second", 'export default async (ctx) => { await ctx.page!.waitFor("#absent") }', timeout_ms: 1_500))

      expect(result_of(run, "second").outcome).to eq("timeout")
    end
  end

  describe "teardown" do
    it "closes the browser after the run, so no browser process is left behind" do
      run = run_steps(browser("b", [ visit ]), teardown: [ browser("clean", [ visit("/dashboard") ]) ])

      expect(run).to be_passed
      expect(result_of(run, "clean", phase: "teardown")).to have_attributes(outcome: "passed")
    end
  end
end
