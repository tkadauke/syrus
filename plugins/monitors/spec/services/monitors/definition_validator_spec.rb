require "rails_helper"
require_relative "../../support/monitor_definitions"

RSpec.describe Monitors::DefinitionValidator, :monitors do
  let(:target) { build_target(allowed_hosts: [ "api.example.com", "mail.example.com:2525" ]).tap(&:valid?) }
  let(:lookup) { found_credentials }

  def validate(definition, lookup: self.lookup)
    described_class.new(target: target, credential_lookup: lookup).call(definition)
  end

  def codes(definition, **options) = validate(definition, **options).refusals.map(&:code)

  def single_step(type, config, **extra) = definition({ "id" => "one", "type" => type, "config" => config }.merge(extra.transform_keys(&:to_s)))

  it "accepts a complete definition and normalizes it" do
    outcome = validate(definition(health_step("extracts" => [ { "name" => "revision", "source" => "json", "path" => "$.revision" } ])))

    expect(outcome).to be_ok
    step = outcome.definition["steps"].first
    expect(step).to include("enabled" => true, "disabled_reason" => nil, "disabled_until" => nil)
    expect(outcome.definition).to include("teardown" => [], "modules" => [], "variables" => {})
    expect(outcome.resolution[:variables][:defined]).to eq([])
  end

  describe "shape" do
    it "refuses what is not an object, an unknown key and a missing or empty step list" do
      expect(codes("steps")).to eq([ :definition_not_object ])
      expect(codes(nil)).to eq([ :definition_not_object ])
      expect(codes(definition.merge("extra" => 1))).to eq([ :definition_key_unknown ])
      expect(codes({ "teardown" => [] })).to eq([ :steps_not_list ])
      expect(codes({ "steps" => [] })).to eq([ :steps_empty ])
      expect(codes({ "steps" => "x" })).to eq([ :steps_not_list ])
      expect(codes(definition.merge("teardown" => "x"))).to eq([ :teardown_not_list ])
    end

    it "accepts symbol keys" do
      expect(validate({ steps: [ { id: "one", type: "wait", config: { duration_ms: 10 } } ] })).to be_ok
    end

    it "reports the path of each problem" do
      outcome = validate(definition(health_step, health_step("id" => "second", "type" => "nope")))

      expect(outcome.refusals.map { |refusal| [ refusal.code, refusal.path ] }).to include([ :step_type_unknown, %w[steps 1 type] ])
    end

    it "validates teardown steps like steps" do
      expect(codes(definition(teardown: [ health_step("id" => "cleanup", "type" => "wait", "config" => {}) ]))).to include(:config_field_missing)
      expect(codes(definition(teardown: [ health_step("id" => "cleanup") ]))).to be_empty
    end
  end

  describe "steps" do
    it "needs a unique, well-formed id and a known type" do
      expect(codes(definition(health_step("id" => "Bad Id")))).to include(:step_id_invalid)
      expect(codes(definition(health_step("id" => nil)))).to include(:step_id_invalid)
      expect(codes(definition(health_step, health_step))).to include(:step_id_duplicate)
      expect(codes(definition(health_step, teardown: [ health_step ]))).to include(:step_id_duplicate)
      expect(codes(definition(health_step("type" => "ftp")))).to include(:step_type_unknown)
      expect(codes(definition("not a step"))).to eq([ :step_not_object ])
      expect(codes(definition(health_step("surprise" => 1)))).to eq([ :step_key_unknown ])
      expect(codes(definition(health_step("config" => "x")))).to include(:config_not_object)
    end

    it "fills in the default timeout" do
      step = validate(single_step("http", { "method" => "GET", "path" => "/" })).definition["steps"].first

      expect(step["config"]["timeout_ms"]).to eq(30_000)
    end
  end

  describe "step types" do
    it "accepts a valid step of every type" do
      steps = [
        { "id" => "h", "type" => "http", "config" => { "method" => "POST", "url" => "https://api.example.com/x", "headers" => { "A" => "b" }, "body" => { "k" => "v" }, "credential" => "api" } },
        { "id" => "b", "type" => "browser", "config" => { "actions" => [ { "action" => "visit", "path" => "/" }, { "action" => "fill", "selector" => "#q", "value" => "x" }, { "action" => "click", "selector" => "button" }, { "action" => "screenshot", "name" => "home" } ] } },
        { "id" => "p", "type" => "poll", "config" => { "step" => { "type" => "http", "config" => { "method" => "GET", "path" => "/job" } }, "interval_ms" => 1000, "deadline_ms" => 30_000 } },
        { "id" => "e", "type" => "email", "config" => { "inbox" => "qa@example.com", "match" => { "subject_contains" => "Welcome" } } },
        { "id" => "t", "type" => "tcp", "config" => { "host" => "mail.example.com", "port" => 2525 } },
        { "id" => "s", "type" => "tls", "config" => { "host" => "api.example.com" } },
        { "id" => "w", "type" => "wait", "config" => { "duration_ms" => 1000 } },
        { "id" => "x", "type" => "script", "config" => { "source" => "export default async (ctx) => {}" } }
      ]

      expect(validate(definition(*steps))).to be_ok
    end

    describe "http" do
      it "needs a method and exactly one of path and url" do
        expect(codes(single_step("http", { "path" => "/" }))).to eq([ :config_field_missing ])
        expect(codes(single_step("http", { "method" => "FETCH", "path" => "/" }))).to eq([ :config_field_not_allowed ])
        expect(codes(single_step("http", { "method" => "GET" }))).to eq([ :config_field_missing ])
        expect(codes(single_step("http", { "method" => "GET", "path" => "/", "url" => "https://api.example.com/" }))).to eq([ :config_field_exclusive ])
        expect(codes(single_step("http", { "method" => "GET", "path" => "no-slash" }))).to eq([ :config_field_invalid ])
        expect(codes(single_step("http", { "method" => "GET", "path" => "/", "headers" => { "A" => 1 } }))).to eq([ :config_field_invalid ])
        expect(codes(single_step("http", { "method" => "GET", "path" => "/", "surprise" => 1 }))).to eq([ :config_key_unknown ])
      end

      it "bounds the timeout" do
        expect(codes(single_step("http", { "method" => "GET", "path" => "/", "timeout_ms" => 10 }))).to eq([ :config_field_out_of_range ])
        expect(codes(single_step("http", { "method" => "GET", "path" => "/", "timeout_ms" => 9_999_999 }))).to eq([ :config_field_out_of_range ])
      end

      it "only reaches hosts on the target's allow-list" do
        expect(codes(single_step("http", { "method" => "GET", "url" => "https://staging.example.com/ok" }))).to be_empty
        expect(codes(single_step("http", { "method" => "GET", "url" => "https://evil.example.net/" }))).to eq([ :host_not_allowed ])
        expect(codes(single_step("http", { "method" => "GET", "url" => "ftp://api.example.com/" }))).to eq([ :url_invalid ])
        expect(codes(single_step("http", { "method" => "GET", "url" => "not a url" }))).to eq([ :url_invalid ])
      end
    end

    describe "browser" do
      it "needs a non-empty list of valid actions" do
        expect(codes(single_step("browser", {}))).to eq([ :config_field_missing ])
        expect(codes(single_step("browser", { "actions" => [] }))).to eq([ :config_field_invalid ])
        expect(codes(single_step("browser", { "actions" => [ "visit" ] }))).to eq([ :config_field_invalid ])
        expect(codes(single_step("browser", { "actions" => [ { "action" => "teleport" } ] }))).to eq([ :config_field_not_allowed ])
        expect(codes(single_step("browser", { "actions" => [ { "action" => "click" } ] }))).to eq([ :config_field_missing ])
        expect(codes(single_step("browser", { "actions" => [ { "action" => "fill", "selector" => "#q" } ] }))).to eq([ :config_field_missing ])
        expect(codes(single_step("browser", { "actions" => [ { "action" => "visit" } ] }))).to eq([ :config_field_missing ])
        expect(codes(single_step("browser", { "actions" => [ { "action" => "visit", "path" => "/", "bogus" => 1 } ] }))).to eq([ :config_key_unknown ])
        expect(codes(single_step("browser", { "actions" => [ { "action" => "visit", "url" => "https://evil.example.net/" } ] }))).to eq([ :host_not_allowed ])
      end
    end

    describe "poll" do
      let(:inner) { { "type" => "http", "config" => { "method" => "GET", "path" => "/job" } } }

      it "polls a step that can be polled, with an interval below the deadline" do
        expect(codes(single_step("poll", { "step" => inner }))).to be_empty
        expect(codes(single_step("poll", {}))).to eq([ :config_field_missing ])
        expect(codes(single_step("poll", { "step" => { "type" => "wait", "config" => { "duration_ms" => 1 } } }))).to eq([ :poll_step_not_pollable ])
        expect(codes(single_step("poll", { "step" => { "type" => "poll", "config" => {} } }))).to eq([ :poll_step_not_pollable ])
        expect(codes(single_step("poll", { "step" => { "type" => "nope" } }))).to eq([ :step_type_unknown ])
        expect(codes(single_step("poll", { "step" => { "type" => "http", "config" => {} } }))).to include(:config_field_missing)
        expect(codes(single_step("poll", { "step" => { "type" => "http" } }))).to eq([ :config_not_object ])
        expect(codes(single_step("poll", { "step" => inner, "interval_ms" => 5000, "deadline_ms" => 2000 }))).to eq([ :config_field_invalid ])
      end

      it "fills in the inner step's defaults and uses its host rules" do
        step = validate(single_step("poll", { "step" => inner })).definition["steps"].first["config"]

        expect(step).to include("interval_ms" => 5_000, "deadline_ms" => 60_000)
        expect(step["step"]["config"]["timeout_ms"]).to eq(30_000)
        expect(codes(single_step("poll", { "step" => { "type" => "http", "config" => { "method" => "GET", "url" => "https://evil.example.net/" } } }))).to eq([ :host_not_allowed ])
      end

      it "takes assertions and extracts from the polled step's type" do
        polled = single_step("poll", { "step" => inner }, "assertions" => [ { "type" => "status", "op" => "equals", "value" => 200 } ], "extracts" => [ { "name" => "state", "source" => "json", "path" => "$.state" } ])

        expect(validate(polled)).to be_ok
        expect(codes(single_step("poll", { "step" => inner }, "assertions" => [ { "type" => "element", "selector" => "a", "check" => "visible" } ]))).to eq([ :assertion_not_applicable ])
      end
    end

    describe "email, tcp, tls, wait and script" do
      it "validates their config" do
        expect(codes(single_step("email", {}))).to eq([ :config_field_missing ])
        expect(codes(single_step("email", { "inbox" => "qa@example.com", "match" => { "body" => "x" } }))).to eq([ :config_key_unknown ])
        expect(codes(single_step("email", { "inbox" => "qa@example.com", "match" => { "from" => 1 } }))).to eq([ :config_field_invalid ])
        expect(codes(single_step("tcp", { "host" => "api.example.com" }))).to eq([ :config_field_missing ])
        expect(codes(single_step("tcp", { "host" => "api.example.com", "port" => 70_000 }))).to eq([ :config_field_out_of_range ])
        expect(codes(single_step("tcp", { "host" => "evil.example.net", "port" => 25 }))).to eq([ :host_not_allowed ])
        expect(codes(single_step("tls", { "host" => "evil.example.net" }))).to eq([ :host_not_allowed ])
        expect(codes(single_step("wait", {}))).to eq([ :config_field_missing ])
        expect(codes(single_step("wait", { "duration_ms" => 0 }))).to eq([ :config_field_out_of_range ])
      end

      it "needs a script step to give a source or a declared shared module, not both" do
        shared = Monitors::SharedModule.create!(name: "helpers")
        shared.update!(current_version: shared.versions.create!(number: 1, source: "export const x = 1"))

        expect(codes(single_step("script", {}))).to eq([ :config_field_missing ])
        expect(codes(single_step("script", { "source" => "x", "module" => "helpers", "export" => "f" }))).to eq([ :config_field_exclusive ])
        expect(codes(single_step("script", { "module" => "helpers", "export" => "f" }))).to eq([ :module_not_declared ])
        with_module = single_step("script", { "module" => "helpers", "export" => "f" }).merge("modules" => [ { "name" => "helpers" } ])
        expect(validate(with_module)).to be_ok
        expect(codes(single_step("script", { "module" => "helpers" }).merge("modules" => [ { "name" => "helpers" } ]))).to eq([ :config_field_missing ])
      end

      it "needs a module export to be an identifier the checker can import" do
        shared = Monitors::SharedModule.create!(name: "helpers")
        shared.update!(current_version: shared.versions.create!(number: 1, source: "export const x = 1"))
        modules = { "modules" => [ { "name" => "helpers" } ] }

        expect(codes(single_step("script", { "module" => "helpers", "export" => "a b" }).merge(modules))).to eq([ :config_field_invalid ])
        expect(codes(single_step("script", { "module" => "helpers", "export" => "x; import(\"fs\")" }).merge(modules))).to eq([ :config_field_invalid ])
        expect(validate(single_step("script", { "module" => "helpers", "export" => "$check_1" }).merge(modules))).to be_ok
      end

      it "lets a script name the target credentials it may attach, and holds them to the target's list" do
        known = single_step("script", { "source" => "export default async () => {}", "credentials" => [ "api" ] })

        expect(validate(known)).to be_ok
        expect(validate(known).resolution[:credentials]).to eq("api" => "staging-api-token")
        expect(codes(single_step("script", { "source" => "x", "credentials" => [ "other" ] }))).to eq([ :credential_not_on_target ])
        expect(codes(single_step("script", { "source" => "x", "credentials" => "api" }))).to eq([ :config_field_invalid ])
      end
    end
  end

  describe "assertions" do
    def assertion_codes(type, assertion, step_type: "http", config: { "method" => "GET", "path" => "/" })
      codes(single_step(step_type, config, "assertions" => [ { "type" => type }.merge(assertion) ]))
    end

    it "gives each assertion an id when it has none and refuses a duplicate" do
      outcome = validate(single_step("http", { "method" => "GET", "path" => "/" }, "assertions" => [ { "type" => "status", "op" => "equals", "value" => 200 }, { "type" => "latency", "max_ms" => 5 } ]))

      expect(outcome.definition["steps"].first["assertions"].map { |assertion| assertion["id"] }).to eq(%w[a1 a2])
      expect(assertion_codes("status", { "id" => "x", "op" => "equals", "value" => 200 })).to be_empty
      dup = single_step("http", { "method" => "GET", "path" => "/" }, "assertions" => [ { "id" => "x", "type" => "latency", "max_ms" => 1 }, { "id" => "x", "type" => "latency", "max_ms" => 2 } ])
      expect(codes(dup)).to eq([ :assertion_id_duplicate ])
      expect(assertion_codes("latency", { "id" => "Bad", "max_ms" => 1 })).to eq([ :assertion_id_invalid ])
    end

    it "refuses an unknown type, key, shape and a type that does not apply to the step" do
      expect(assertion_codes("magic", {})).to eq([ :assertion_type_unknown ])
      expect(assertion_codes("latency", { "max_ms" => 5, "wat" => 1 })).to eq([ :assertion_key_unknown ])
      expect(codes(single_step("http", { "method" => "GET", "path" => "/" }, "assertions" => [ "status" ]))).to eq([ :assertion_not_object ])
      expect(codes(single_step("http", { "method" => "GET", "path" => "/" }, "assertions" => "x"))).to eq([ :assertions_not_list ])
      expect(assertion_codes("element", { "selector" => "a", "check" => "visible" })).to eq([ :assertion_not_applicable ])
      expect(assertion_codes("cert_expiry", { "min_days" => 5 })).to eq([ :assertion_not_applicable ])
      expect(assertion_codes("status", { "op" => "equals", "value" => 200 }, step_type: "wait", config: { "duration_ms" => 1 })).to eq([ :assertion_not_applicable ])
      expect(assertion_codes("latency", { "max_ms" => 5 }, step_type: "wait", config: { "duration_ms" => 1 })).to be_empty
    end

    it "validates status" do
      expect(assertion_codes("status", { "op" => "in_range", "value" => [ 200, 299 ] })).to be_empty
      expect(assertion_codes("status", { "op" => "equals", "value" => 99 })).to eq([ :assertion_field_invalid ])
      expect(assertion_codes("status", { "op" => "in_range", "value" => [ 200, 700 ] })).to eq([ :assertion_field_invalid ])
      expect(assertion_codes("status", { "op" => "contains", "value" => 200 })).to eq([ :comparison_operator_unknown ])
      expect(assertion_codes("status", { "value" => 200 })).to eq([ :assertion_field_missing ])
    end

    it "validates header" do
      expect(assertion_codes("header", { "name" => "content-type", "op" => "contains", "value" => "json" })).to be_empty
      expect(assertion_codes("header", { "name" => "etag", "op" => "exists" })).to be_empty
      expect(assertion_codes("header", { "op" => "exists" })).to eq([ :assertion_field_missing ])
      expect(assertion_codes("header", { "name" => "etag", "op" => "equals", "value" => 1 })).to include(:assertion_field_invalid)
    end

    describe "json" do
      it "accepts every operator the design lists" do
        {
          "equals" => "ok", "not_equals" => "failed", "exists" => nil, "missing" => nil, "contains" => "ok",
          "length_equals" => 2, "length_at_least" => 1, "length_at_most" => 9, "length_greater_than" => 0, "length_less_than" => 9,
          "number_equals" => 3, "number_at_least" => 1, "number_at_most" => 9, "number_greater_than" => 0, "number_less_than" => 9
        }.each do |operator, value|
          assertion = { "path" => "$.items", "op" => operator }
          assertion["value"] = value unless value.nil?
          expect(assertion_codes("json", assertion)).to be_empty, "expected #{operator} to be accepted"
        end
      end

      it "refuses a regular-expression operator under every name, with its own code" do
        Monitors::Comparison::REGEX_OPERATORS.each do |operator|
          expect(assertion_codes("json", { "path" => "$.a", "op" => operator, "value" => "x.*" })).to eq([ :regex_operator_not_supported ])
        end
      end

      it "refuses an unknown operator, a value that does not fit it and a bad or missing path" do
        expect(assertion_codes("json", { "path" => "$.a", "op" => "approximately", "value" => 1 })).to eq([ :comparison_operator_unknown ])
        expect(assertion_codes("json", { "path" => "$.a", "op" => "number_at_least", "value" => "five" })).to eq([ :comparison_value_invalid ])
        expect(assertion_codes("json", { "path" => "$.a", "op" => "exists", "value" => 1 })).to eq([ :comparison_value_invalid ])
        expect(assertion_codes("json", { "path" => "state", "op" => "exists" })).to eq([ :assertion_field_invalid ])
        expect(assertion_codes("json", { "op" => "exists" })).to eq([ :assertion_field_missing ])
        expect(assertion_codes("json", { "path" => "$.a" })).to eq([ :assertion_field_missing ])
        expect(assertion_codes("json", { "path" => "$.items[0].name", "op" => "exists" })).to be_empty
      end
    end

    it "validates json_schema, body_contains, latency and cert_expiry" do
      expect(assertion_codes("json_schema", { "schema" => { "type" => "object" } })).to be_empty
      expect(assertion_codes("json_schema", { "schema" => {} })).to eq([ :assertion_field_invalid ])
      expect(assertion_codes("json_schema", {})).to eq([ :assertion_field_missing ])
      expect(assertion_codes("body_contains", { "value" => "ok" })).to be_empty
      expect(assertion_codes("body_contains", { "value" => "" })).to eq([ :assertion_field_invalid ])
      expect(assertion_codes("latency", { "max_ms" => 800 })).to be_empty
      expect(assertion_codes("latency", { "max_ms" => 0 })).to eq([ :assertion_field_invalid ])
      expect(assertion_codes("latency", {})).to eq([ :assertion_field_missing ])
      expect(assertion_codes("cert_expiry", { "min_days" => 14 }, step_type: "tls", config: { "host" => "api.example.com" })).to be_empty
      expect(assertion_codes("cert_expiry", { "min_days" => 0 }, step_type: "tls", config: { "host" => "api.example.com" })).to eq([ :assertion_field_invalid ])
    end

    it "validates element and url for browser steps" do
      config = { "actions" => [ { "action" => "visit", "path" => "/" } ] }

      expect(assertion_codes("element", { "selector" => "h1", "check" => "visible" }, step_type: "browser", config: config)).to be_empty
      expect(assertion_codes("element", { "selector" => "h1", "check" => "text", "op" => "contains", "value" => "Hi" }, step_type: "browser", config: config)).to be_empty
      expect(assertion_codes("element", { "selector" => "li", "check" => "count", "op" => "number_at_least", "value" => 1 }, step_type: "browser", config: config)).to be_empty
      expect(assertion_codes("element", { "selector" => "li", "check" => "count", "op" => "contains", "value" => 1 }, step_type: "browser", config: config)).to eq([ :comparison_operator_unknown ])
      expect(assertion_codes("element", { "selector" => "h1", "check" => "visible", "op" => "equals" }, step_type: "browser", config: config)).to eq([ :assertion_field_invalid ])
      expect(assertion_codes("element", { "selector" => "h1", "check" => "glowing" }, step_type: "browser", config: config)).to eq([ :assertion_field_invalid ])
      expect(assertion_codes("element", { "selector" => "h1" }, step_type: "browser", config: config)).to eq([ :assertion_field_missing ])
      expect(assertion_codes("url", { "part" => "path", "op" => "equals", "value" => "/dashboard" }, step_type: "browser", config: config)).to be_empty
      expect(assertion_codes("url", { "part" => "host", "op" => "equals", "value" => "x" }, step_type: "browser", config: config)).to eq([ :assertion_field_invalid ])
      expect(assertion_codes("url", { "part" => "path", "op" => "equals", "value" => 1 }, step_type: "browser", config: config)).to eq([ :assertion_field_invalid ])
    end

    it "validates a script assertion's shape only" do
      expect(assertion_codes("script", { "source" => "export default (r) => {}" })).to be_empty
      expect(assertion_codes("script", {})).to eq([ :assertion_field_missing ])
      expect(assertion_codes("script", { "source" => "x", "module" => "m" })).to include(:assertion_field_invalid)
      expect(assertion_codes("script", { "module" => "m", "export" => "check" })).to eq([ :module_not_declared ])
      expect(assertion_codes("script", { "module" => "m", "export" => "not valid" })).to include(:assertion_field_invalid)
    end
  end

  describe "extracts and variables" do
    let(:login) { health_step("id" => "login", "extracts" => [ { "name" => "token", "source" => "json", "path" => "$.token" } ]) }

    it "makes an extracted value available to later steps only" do
      later = { "id" => "use", "type" => "http", "config" => { "method" => "GET", "path" => "/items/{{token}}" } }

      expect(validate(definition(login, later))).to be_ok
      expect(validate(definition(login, later)).resolution[:variables]).to include(defined: [], used: [ "token" ])
      expect(codes(definition(later, login))).to eq([ :variable_unresolved ])
      expect(codes(definition(later))).to eq([ :variable_unresolved ])
    end

    it "lets teardown steps use values extracted by the steps" do
      cleanup = { "id" => "cleanup", "type" => "http", "config" => { "method" => "DELETE", "path" => "/items/{{token}}" } }

      expect(codes(definition(login, teardown: [ cleanup ]))).to be_empty
    end

    it "resolves declared variables, in strings nested anywhere in the config" do
      step = { "id" => "use", "type" => "http", "config" => { "method" => "POST", "path" => "/x", "headers" => { "X" => "{{ greeting }}" }, "body" => { "list" => [ "{{greeting}}", "{{unknown}}" ] } } }

      expect(codes(definition(step, variables: { "greeting" => "hello" }))).to eq([ :variable_unresolved ])
      expect(validate(definition(step, variables: { "greeting" => "hi", "unknown" => 1 }))).to be_ok
    end

    it "does not read a script's source as a template" do
      step = { "id" => "s", "type" => "script", "config" => { "source" => "const x = `{{notAVariable}}`" } }

      expect(validate(definition(step))).to be_ok
    end

    it "refuses a duplicate extract name, a name that is already a variable and an invalid declaration" do
      twice = health_step("id" => "again", "extracts" => [ { "name" => "token", "source" => "json", "path" => "$.token" } ])

      expect(codes(definition(login, twice))).to eq([ :extract_name_duplicate ])
      expect(codes(definition(login, variables: { "token" => "x" }))).to eq([ :extract_name_duplicate ])
      expect(codes(definition(health_step, variables: { "Bad" => "x" }))).to eq([ :variable_name_invalid ])
      expect(codes(definition(health_step, variables: { "a" => { "b" => 1 } }))).to eq([ :variable_value_invalid ])
      expect(codes(definition(health_step, variables: [ "a" ]))).to eq([ :variables_not_object ])
    end

    it "validates extract shape and sources by step type" do
      step = ->(extract) { definition(health_step("extracts" => [ extract ])) }

      expect(codes(step.call({ "name" => "code", "source" => "status" }))).to be_empty
      expect(codes(step.call({ "name" => "etag", "source" => "header", "path" => "etag" }))).to be_empty
      expect(codes(step.call({ "name" => "x", "source" => "json" }))).to eq([ :extract_field_missing ])
      expect(codes(step.call({ "name" => "x", "source" => "text", "path" => "a" }))).to eq([ :extract_source_unknown ])
      expect(codes(step.call({ "name" => "Bad", "source" => "status" }))).to eq([ :extract_name_invalid ])
      expect(codes(step.call({ "name" => "x", "source" => "status", "extra" => 1 }))).to eq([ :extract_key_unknown ])
      expect(codes(step.call("x"))).to eq([ :extract_not_object ])
      expect(codes(definition(health_step("extracts" => "x")))).to eq([ :extracts_not_list ])
    end
  end

  describe "credentials" do
    let(:with_credential) { single_step("http", { "method" => "GET", "path" => "/", "credential" => "api" }) }

    it "resolves a credential the target names to its credential-store name" do
      outcome = validate(with_credential)

      expect(outcome).to be_ok
      expect(outcome.resolution[:credentials]).to eq("api" => "staging-api-token")
    end

    it "refuses a credential the target does not have, one the store cannot find and an ambiguous one" do
      expect(codes(single_step("http", { "method" => "GET", "path" => "/", "credential" => "other" }))).to eq([ :credential_not_on_target ])
      expect(codes(with_credential, lookup: ->(_name) { :missing })).to eq([ :credential_unresolved ])
      expect(codes(with_credential, lookup: ->(_name) { :ambiguous })).to eq([ :credential_ambiguous ])
    end

    it "uses a polled step's credential" do
      poll = single_step("poll", { "step" => { "type" => "http", "config" => { "method" => "GET", "path" => "/", "credential" => "api" } } })

      expect(validate(poll).resolution[:credentials]).to eq("api" => "staging-api-token")
      expect(codes(poll, lookup: ->(_name) { :missing })).to eq([ :credential_unresolved ])
    end
  end

  describe "enabled state" do
    it "keeps a step enabled by default and drops stray disable data" do
      step = validate(definition(health_step("disabled_reason" => "x", "disabled_until" => "2030-01-01T00:00:00Z"))).definition["steps"].first

      expect(step.values_at("enabled", "disabled_reason", "disabled_until")).to eq([ true, nil, nil ])
    end

    it "needs a reason to disable a step and accepts an optional expiry" do
      expect(codes(definition(health_step("enabled" => false)))).to eq([ :disable_reason_required ])
      expect(codes(definition(health_step("enabled" => false, "disabled_reason" => " ")))).to eq([ :disable_reason_required ])
      expect(codes(definition(health_step("enabled" => "no")))).to eq([ :step_enabled_not_boolean ])

      disabled = validate(definition(health_step("enabled" => false, "disabled_reason" => "flaky", "disabled_until" => "2030-01-01T12:00:00+02:00"))).definition["steps"].first
      expect(disabled.values_at("enabled", "disabled_reason", "disabled_until")).to eq([ false, "flaky", "2030-01-01T10:00:00Z" ])
      expect(validate(definition(health_step("enabled" => false, "disabled_reason" => "flaky"))).definition["steps"].first["disabled_until"]).to be_nil
      expect(codes(definition(health_step("enabled" => false, "disabled_reason" => "x", "disabled_until" => "next week")))).to eq([ :disable_expiry_invalid ])
    end
  end

  describe "shared modules" do
    let!(:shared) do
      Monitors::SharedModule.create!(name: "helpers").tap do |record|
        first = record.versions.create!(number: 1, source: "export const a = 1")
        second = record.versions.create!(number: 2, source: "export const a = 2")
        record.update!(current_version: second)
        first
      end
    end

    it "pins an unversioned reference to the module's current version" do
      outcome = validate(definition(health_step, modules: [ { "name" => "helpers" } ]))

      expect(outcome.definition["modules"]).to eq([ { "name" => "helpers", "version" => 2 } ])
      expect(outcome.resolution[:modules]).to eq("helpers" => 2)
      expect(validate(definition(health_step, modules: [ { "name" => "helpers", "version" => 1 } ])).definition["modules"]).to eq([ { "name" => "helpers", "version" => 1 } ])
    end

    it "refuses an unknown module or version, a duplicate, a bad entry and a bad list" do
      expect(codes(definition(health_step, modules: [ { "name" => "nope" } ]))).to eq([ :module_unknown ])
      expect(codes(definition(health_step, modules: [ { "name" => "helpers", "version" => 9 } ]))).to eq([ :module_version_unknown ])
      expect(codes(definition(health_step, modules: [ { "name" => "helpers" }, { "name" => "helpers" } ]))).to eq([ :module_duplicate ])
      expect(codes(definition(health_step, modules: [ "helpers" ]))).to eq([ :module_not_object ])
      expect(codes(definition(health_step, modules: [ { "name" => "helpers", "path" => "x" } ]))).to eq([ :module_key_unknown ])
      expect(codes(definition(health_step, modules: "helpers"))).to eq([ :modules_not_list ])
    end
  end
end
