require "uri"

module Monitors
  module Packs
    # Importable production-to-staging checks. All product knowledge stays in
    # this definition and its sandboxed module, outside the monitor runner.
    class SyrusStaging
      REQUIRED_TARGET_FIELDS = %i[name base_url allowed_hosts repository_id].freeze
      REQUIRED_CREDENTIALS = %i[staging_api github_api].freeze
      WORKER_OSES = %w[linux macos].freeze
      PROVIDER_PATTERN = /\A[a-z][a-z0-9_]*\z/

      Prepared = Data.define(:value, :refusals) { def ok? = refusals.empty? }

      def initialize(provider_matrix:, github_api_url: "https://api.github.com")
        @provider_matrix = provider_matrix.to_h.stringify_keys.transform_values { |oses| Array(oses).map(&:to_s).uniq }
        @github_api_url = github_api_url.to_s.chomp("/")
      end

      def requirements = { target_fields: REQUIRED_TARGET_FIELDS, credentials: REQUIRED_CREDENTIALS, provider_matrix: true }
      def module_name = "syrus_staging"

      def prepare(target:, credentials:)
        target = target.to_h.symbolize_keys
        credentials = credentials.to_h.symbolize_keys
        refusals = input_refusals(target, credentials)
        return Prepared.new(value: nil, refusals:) if refusals.any?

        Prepared.new(value: {
          target: target.slice(*REQUIRED_TARGET_FIELDS).merge(
            allowed_hosts: Array(target[:allowed_hosts]) + [ URI.parse(@github_api_url).host ],
            credential_refs: [
              { "name" => "staging_api", "credential" => credentials.fetch(:staging_api).to_s },
              { "name" => "github_api", "credential" => credentials.fetch(:github_api).to_s }
            ]
          ),
          modules: [ { name: module_name, description: "Syrus API helpers for the staging starter pack", source: shared_module_source } ],
          monitors: monitor_attributes
        }, refusals: [])
      end

      private

      attr_reader :provider_matrix, :github_api_url

      def input_refusals(target, credentials)
        empty_matrix = provider_matrix.empty? || provider_matrix.values.all?(&:empty?)
        (empty_matrix ? [ Refusal.new(:pack_provider_matrix_empty, path: [ "provider_matrix" ]) ] : []) + REQUIRED_TARGET_FIELDS.filter_map do |key|
          missing = key == :allowed_hosts ? !target.key?(key) : target[key].blank?
          Refusal.new(:pack_target_field_required, path: [ "target", key ], field: key) if missing
        end +
          REQUIRED_CREDENTIALS.filter_map { |key| Refusal.new(:pack_credential_required, path: [ "credentials", key ], credential: key) if credentials[key].blank? } +
          provider_matrix.flat_map do |provider, oses|
            [ (Refusal.new(:pack_provider_invalid, path: [ "provider_matrix", provider ], provider:) unless provider.match?(PROVIDER_PATTERN)),
              *oses.map { |os| Refusal.new(:pack_worker_os_invalid, path: [ "provider_matrix", provider ], worker_os: os) unless WORKER_OSES.include?(os) } ].compact
          end
      end

      def monitor_attributes
        [
          monitor("Syrus staging: sign-in and dashboard", 5, sign_in_definition),
          monitor("Syrus staging: engine health", 5, engine_health_definition),
          monitor("Syrus staging: provider probes", 30, provider_probes_definition),
          monitor("Syrus staging: chat turn", 60, script_definition("chat_turn", "openChatAndWaitForReply", 180_000)),
          monitor("Syrus staging: issue intake", 60, script_definition("issue_intake", "createIssueAndWaitForJob", 300_000)),
          monitor("Syrus staging: direct Job to PR", 120, direct_job_definition, after_deploy: true),
          monitor("Syrus staging: landing", 1_440, script_definition("landing", "approveCanaryAndWaitForMerge", 600_000))
        ]
      end

      def monitor(name, interval, definition, after_deploy: false)
        definition["modules"] = [ { "name" => module_name, "version" => 1 } ] if (definition["steps"] + definition["teardown"]).any? { |step| step["type"] == "script" }
        { name:, definition:, settings: { interval_minutes: interval, after_deploy:, alert_policy: "alert_only", product_regression_handling: "offer_fix" } }
      end

      def sign_in_definition
        definition(browser("dashboard", [
          { "action" => "visit", "path" => "/users/sign_in" },
          { "action" => "wait_for", "selector" => "[data-monitor=sign-in-ready]" },
          { "action" => "click", "selector" => "[data-monitor=sign-in]" },
          { "action" => "wait_for", "selector" => "[data-monitor=dashboard]" }
        ], assertions: [
          { "id" => "dashboard_visible", "type" => "element", "selector" => "[data-monitor=dashboard]", "check" => "visible" },
          { "id" => "dashboard_url", "type" => "url", "part" => "path", "op" => "equals", "value" => "/dashboard" }
        ]))
      end

      def engine_health_definition
        definition(
          http("version_and_workers", "GET", "/api/v1/admin/version", assertions: [
            json("version", "$.request_handler.version", "exists"),
            json("workers", "$.worker_health.current", "exists")
          ]),
          http("recurring_tasks", "GET", "/api/v1/admin/overview?page=recurring", assertions: [
            json("recurring_reachable", "$.recurring.unreachable", "missing"),
            json("recurring_current", "$.recurring.overdue", "length_equals", 0)
          ]),
          http("critical_invariants", "GET", "/api/v1/admin/invariants", assertions: [
            json("invariants_ok", "$.ok", "equals", true),
            json("no_violations", "$.violations", "length_equals", 0)
          ])
        )
      end

      def provider_probes_definition
        definition(*provider_matrix.sort.flat_map do |provider, oses|
          oses.sort.flat_map do |os|
            key = "#{provider}_#{os}".gsub(/[^a-z0-9_]/, "_")
            [
              http("start_#{key}", "POST", "/api/v1/admin/provider_probes", body: { "provider_probe" => { "provider" => provider, "worker_os" => os } }, assertions: [ status("accepted", 202) ], extracts: [ { "name" => "probe_#{key}", "source" => "json", "path" => "$.provider_probe.id" } ]),
              poll("wait_#{key}", "/api/v1/admin/provider_probes/{{probe_#{key}}}", [ json("passed", "$.provider_probe.result", "equals", "passed") ])
            ]
          end
        end)
      end

      def script_definition(id, export, timeout) = definition(script(id, export, timeout))
      def direct_job_definition
        definition(script("direct_job", "createDirectJobAndWaitForPr", 600_000), teardown: [ script("direct_job_cleanup", "cleanupDirectJob", 120_000) ], variables: { "providers" => provider_matrix.keys.sort.join(",") })
      end
      def definition(*steps, teardown: [], variables: {}) = { "steps" => steps, "teardown" => teardown, "variables" => { "github_api_url" => github_api_url }.merge(variables) }

      def http(id, method, path, body: nil, assertions: [], extracts: [])
        config = { "method" => method, "path" => path, "credential" => "staging_api", "timeout_ms" => 30_000 }
        config["body"] = body if body
        { "id" => id, "type" => "http", "config" => config, "assertions" => assertions, "extracts" => extracts }
      end

      def browser(id, actions, assertions: []) = { "id" => id, "type" => "browser", "config" => { "actions" => actions, "credential" => "staging_api", "timeout_ms" => 60_000 }, "assertions" => assertions, "extracts" => [] }
      def poll(id, path, assertions) = { "id" => id, "type" => "poll", "config" => { "step" => { "type" => "http", "config" => { "method" => "GET", "path" => path, "credential" => "staging_api", "timeout_ms" => 15_000 } }, "interval_ms" => 5_000, "deadline_ms" => 120_000 }, "assertions" => assertions, "extracts" => [] }
      def script(id, export, timeout) = { "id" => id, "type" => "script", "config" => { "module" => module_name, "export" => export, "credentials" => %w[staging_api github_api], "timeout_ms" => timeout }, "assertions" => [], "extracts" => [] }
      def status(id, value) = { "id" => id, "type" => "status", "op" => "equals", "value" => value }
      def json(id, path, op, value = nil) = { "id" => id, "type" => "json", "path" => path, "op" => op }.tap { |item| item["value"] = value unless value.nil? }

      def shared_module_source
        <<~'TS'
          type JsonValue = Json | Json[] | string | number | boolean | null | undefined;
          interface Json { [key: string]: JsonValue }
          const asJson = (value: JsonValue): Json => value !== null && typeof value === "object" && !Array.isArray(value) ? value : {};
          const asJsonArray = (value: JsonValue): Json[] => Array.isArray(value) ? value.map(asJson) : [];
          const request = async (ctx: ScriptContext, method: string, target: string, body?: object, credential = "staging_api"): Promise<Json> => {
            const location = target.startsWith("http") ? { url: target } : { path: target };
            const response = await ctx.http.request({ method, ...location, body, credential });
            ctx.expect(response.status, `${method} ${target}`).in_range([200, 299]);
            return response.json() as Json;
          };
          export const waitForState = async (ctx: ScriptContext, path: string, state: string, deadlineMs = 300000): Promise<Json> => {
            const deadline = Date.now() + deadlineMs;
            let value: Json = {};
            while (Date.now() < deadline) {
              const envelope = await request(ctx, "GET", path);
              value = asJson(envelope.job ?? envelope.provider_probe ?? envelope);
              if (value.state === state) return value;
              await ctx.sleep(5000);
            }
            ctx.expect(value.state, `${path} state`).equals(state);
            return value;
          };
          export const openChatAndWaitForReply: ScriptStepFunction = async (ctx) => {
            const created = await request(ctx, "POST", "/api/v1/app/chats", { chat: { title: "Staging monitor" } });
            const id = asJson(created.chat).id;
            await request(ctx, "POST", `/api/v1/app/chats/${id}/message`, { message: "Call the time tool once." });
            const deadline = Date.now() + 180000;
            let replies: Json[] = [];
            while (Date.now() < deadline) {
              const messages = asJsonArray((await request(ctx, "GET", `/api/v1/app/chats/${id}/messages`)).messages);
              replies = messages.filter((message) => message.role === "assistant" && Array.isArray(message.tool_calls) && message.tool_calls.length > 0);
              if (replies.length > 0) return;
              await ctx.sleep(5000);
            }
            ctx.expect(replies, "chat replies with tool calls").length_at_least(1);
          };
          export const createIssueAndWaitForJob: ScriptStepFunction = async (ctx) => {
            const root = String(ctx.vars.github_api_url);
            const issue = await request(ctx, "POST", `${root}/repos/tkadauke/syrus-test/issues`, { title: `Monitor canary ${ctx.run.id}`, body: "Staging issue-intake canary", labels: ["syrus"] }, "github_api");
            ctx.vars.issue_number = Number(issue.number);
            const deadline = Date.now() + 300000;
            let jobs: Json[] = [];
            while (Date.now() < deadline) {
              jobs = asJsonArray((await request(ctx, "GET", `/api/v1/admin/jobs?repo=tkadauke/syrus-test&issue_number=${issue.number}`)).jobs);
              if (jobs.length > 0) return;
              await ctx.sleep(5000);
            }
            ctx.expect(jobs, "ingested Jobs").length_at_least(1);
          };
          export const createDirectJobAndWaitForPr: ScriptStepFunction = async (ctx) => {
            const providers = String(ctx.vars.providers).split(",").filter(Boolean);
            const provider = providers[ctx.run.id % providers.length];
            const created = await request(ctx, "POST", "/api/v1/admin/jobs", { job: { repository: "tkadauke/syrus-test", title: `Monitor direct canary ${ctx.run.id}`, prompt: "Add one line to canary.txt.", agent_provider: provider } });
            const createdJob = asJson(created.job);
            ctx.vars.job_id = Number(createdJob.id);
            const job = await waitForState(ctx, `/api/v1/admin/jobs/${createdJob.id}`, "implemented", 600000);
            ctx.expect(job.pr_number, "direct Job PR").exists();
            ctx.vars.pr_number = Number(job.pr_number);
            ctx.vars.branch_name = String(job.branch_name);
          };
          export const cleanupDirectJob: ScriptStepFunction = async (ctx) => {
            const root = String(ctx.vars.github_api_url);
            if (typeof ctx.vars.pr_number === "number") await request(ctx, "PATCH", `${root}/repos/tkadauke/syrus-test/pulls/${ctx.vars.pr_number}`, { state: "closed" }, "github_api");
            if (typeof ctx.vars.branch_name === "string") await request(ctx, "DELETE", `${root}/repos/tkadauke/syrus-test/git/refs/heads/${encodeURIComponent(ctx.vars.branch_name)}`, undefined, "github_api");
          };
          export const approveCanaryAndWaitForMerge: ScriptStepFunction = async (ctx) => {
            const jobs = asJsonArray((await request(ctx, "GET", "/api/v1/admin/jobs?repo=tkadauke/syrus-test&state=implemented&kind=direct")).jobs);
            const job = jobs[0];
            ctx.expect(job, "landing canary").exists();
            await request(ctx, "POST", `/api/v1/app/jobs/${job.id}/approve`, { reason: "staging landing monitor" });
            await waitForState(ctx, `/api/v1/admin/jobs/${job.id}`, "closed", 600000);
          };
        TS
      end
    end
  end
end
