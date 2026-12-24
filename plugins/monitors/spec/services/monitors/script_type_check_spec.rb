require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

# Scripts are type-checked when a version is saved; a type error refuses the
# save with a typed refusal at the script's position (DOC-49 4.3).
RSpec.describe Monitors::ScriptTypeCheck, :monitors do
  before { skip "node is not available" unless system("node --version", out: File::NULL, err: File::NULL) }

  let(:target) { create_target }
  let(:rules) { Monitors::RuleService.new(credential_lookup: found_credentials, dry_run_proof: passed_dry_run) }

  def script_step(id, source, **config) = { "id" => id, "type" => "script", "config" => { "source" => source }.merge(config.transform_keys(&:to_s)) }

  def refusals_for(definition) = described_class.definition(definition.deep_stringify_keys)

  describe ".definition" do
    it "accepts scripts that use the context types" do
      source = "export default async (ctx: ScriptContext) => { const r = await ctx.http.request({ path: \"/x\" }); ctx.expect(r.status, \"status\").equals(200); ctx.vars.id = r.json() as string; };"

      expect(refusals_for(definition(script_step("s", source)))).to be_empty
    end

    it "returns nothing, without running the checker, when there are no scripts" do
      expect(Syrus::Host::ProcessRunner).not_to receive(:new)

      expect(refusals_for(definition(health_step))).to be_empty
    end

    it "refuses a type error at the script's position with the diagnostic's code" do
      source = "export default async (ctx: ScriptContext) => {\n  const count: number = ctx.vars.name;\n};"

      refusals = refusals_for(definition(script_step("s", source)))

      expect(refusals.map(&:code)).to eq([ :script_type_error ])
      expect(refusals.first.path).to eq(%w[steps 0 config source])
      expect(refusals.first.fields).to include(line: 2, ts_code: 2322, module: nil)
    end

    it "refuses a script that is not a function of the right context, or has no default export" do
      codes = ->(source) { refusals_for(definition(script_step("s", source))).map { |refusal| refusal.fields[:ts_code] } }

      expect(codes.call("export const nothing = 1;")).to eq([ 1192 ])
      expect(codes.call("export default async (ctx: ScriptContext, extra: string) => {};")).not_to be_empty
    end

    it "refuses what a sandboxed script cannot do: fetch, process, node modules, enums, untyped parameters" do
      codes = ->(source) { refusals_for(definition(script_step("s", source))).map { |refusal| refusal.fields[:ts_code] } }

      expect(codes.call("export default async () => { await fetch(\"http://x\"); };")).to eq([ 2304 ])
      expect(codes.call("export default async () => { console.log(process.env); };")).not_to be_empty
      expect(codes.call("import fs from \"node:fs\"; export default async () => { fs.readFileSync(\"/etc/passwd\"); };")).not_to be_empty
      expect(codes.call("enum Kind { A } export default async () => { Kind.A; };")).to include(1294)
      expect(codes.call("export default async (ctx) => {};")).to include(7006)
    end

    it "refuses a script that imports another script, a relative path or an undeclared module" do
      shared = Monitors::RuleService.new.create_shared_module(name: "helpers", source: "export const a = 1;").value
      other = script_step("o", "export const x = 1; export default async () => {};")
      relative = script_step("r", "import \"./s0\"; export default async () => {};")
      undeclared = script_step("u", "import { a } from \"monitor:helpers\"; export default async () => { a; };")
      declared = script_step("d", "import { a } from \"monitor:helpers\"; export default async () => { a; };")

      expect(refusals_for(definition(other, relative)).map { |refusal| refusal.fields[:ts_code] }).to include(2882)
      expect(refusals_for(definition(undeclared)).map { |refusal| refusal.fields[:ts_code] }).to include(2307)
      expect(refusals_for(definition(declared, modules: [ { "name" => "helpers", "version" => shared.number } ]))).to be_empty
    end

    it "checks a module export against the function type its use needs" do
      Monitors::RuleService.new.create_shared_module(name: "helpers", source: "export const step = async (ctx: ScriptContext) => {};\nexport const notAFunction = 3;")
      modules = [ { "name" => "helpers", "version" => 1 } ]

      good = definition(script_step("s", nil, module: "helpers", export: "step").tap { |step| step["config"].delete("source") }, modules: modules)
      bad = definition(script_step("s", nil, module: "helpers", export: "notAFunction").tap { |step| step["config"].delete("source") }, modules: modules)

      expect(refusals_for(good)).to be_empty
      expect(refusals_for(bad).first).to have_attributes(code: :script_type_error, path: %w[steps 0 config export])
    end

    it "checks a script assertion as a function of the assertion context and the step result" do
      assertion = ->(source) { definition(health_step("assertions" => [ { "id" => "a", "type" => "script", "source" => source } ])) }

      expect(refusals_for(assertion.call("export default (ctx: ScriptAssertionContext, result: ScriptStepResult) => { ctx.expect(result.status, \"s\").equals(200); };"))).to be_empty
      expect(refusals_for(assertion.call("export default async (ctx: ScriptAssertionContext) => { await ctx.http.request({}); };")).first.path).to eq(%w[steps 0 assertions 0 source])
    end

    it "checks teardown scripts and the script of a poll" do
      bad = "export default async (ctx: ScriptContext) => { const n: number = \"x\"; };"
      poll = { "id" => "p", "type" => "poll", "config" => { "step" => { "type" => "script", "config" => { "source" => bad } }, "interval_ms" => 1000, "deadline_ms" => 5000 } }

      expect(refusals_for(definition(health_step, teardown: [ script_step("t", bad) ])).first.path).to eq(%w[teardown 0 config source])
      expect(refusals_for(definition(poll)).first.path).to eq(%w[steps 0 config step config source])
    end

    it "refuses with type_checker_failed when the checker cannot run" do
      refusals = described_class.definition(definition(script_step("s", "export default async () => {};")).deep_stringify_keys, node: "/nonexistent/node")

      expect(refusals.map(&:code)).to eq([ :type_checker_failed ])
    end
  end

  describe ".shared_module" do
    it "refuses a module that does not type-check, naming it" do
      refusals = described_class.shared_module(name: "helpers", source: "export const a: number = \"x\";")

      expect(refusals.map(&:code)).to eq([ :script_type_error ])
      expect(refusals.first).to have_attributes(path: [ "source" ])
      expect(refusals.first.fields).to include(module: "helpers", ts_code: 2322)
    end

    it "lets a module import another shared module" do
      Monitors::RuleService.new.create_shared_module(name: "base", source: "export const a = 1;")

      expect(described_class.shared_module(name: "helpers", source: "import { a } from \"monitor:base\"; export const b = a + 1;")).to be_empty
    end
  end

  describe "saving" do
    it "refuses to create a monitor whose script has a type error, and creates nothing" do
      bad = definition(script_step("s", "export default async (ctx: ScriptContext) => { const n: number = \"x\"; };"))

      result = rules.create_monitor(name: "scripted", target: target, definition: bad)

      expect(result.codes).to eq([ :script_type_error ])
      expect(Monitors::Monitor.where(name: "scripted")).to be_empty
    end

    it "refuses an update with a type error and keeps the current version" do
      monitor = rules.create_monitor(name: "scripted", target: target, definition: definition(script_step("s", "export default async (ctx: ScriptContext) => { ctx.log(\"a\"); };"))).value.monitor
      current = monitor.current_version

      result = rules.update_monitor(monitor, definition: definition(script_step("s", "export default async (ctx: ScriptContext) => { ctx.nope(); };")))

      expect(result.codes).to eq([ :script_type_error ])
      expect(monitor.reload.current_version).to eq(current)
      expect(monitor.versions.count).to eq(1)
    end

    it "refuses a dry run of a script that does not type-check" do
      result = rules.dry_run(definition(script_step("s", "export default async () => { nope(); };")), target: target)

      expect(result.codes).to eq([ :script_type_error ])
    end

    it "refuses to save or update a shared module with a type error" do
      expect(rules.create_shared_module(name: "helpers", source: "export const a: string = 1;").codes).to eq([ :script_type_error ])
      expect(Monitors::SharedModule.count).to eq(0)

      shared = rules.create_shared_module(name: "helpers", source: "export const a = 1;").value.shared_module
      expect(rules.update_shared_module(shared, source: "export const a: string = 1;").codes).to eq([ :script_type_error ])
      expect(shared.reload.versions.count).to eq(1)
    end

    it "saves a script monitor that type-checks and pins its modules" do
      rules.create_shared_module(name: "helpers", source: "export const a = 1;")
      source = "import { a } from \"monitor:helpers\"; export default async (ctx: ScriptContext) => { ctx.log(String(a)); };"

      result = rules.create_monitor(name: "scripted", target: target, definition: definition(script_step("s", source), modules: [ { "name" => "helpers" } ]))

      expect(result).to be_ok
      expect(result.value.version.definition["modules"]).to eq([ { "name" => "helpers", "version" => 1 } ])
    end

    it "renders a type error as a localized message with its position" do
      refusal = described_class.shared_module(name: "helpers", source: "export const a: number = \"x\";").first

      expect(refusal.message(locale: :en)).to include("TS2322", "line 1")
      expect(refusal.message(locale: :de)).to include("Zeile 1")
      expect(refusal.message(locale: :la)).to include("linea 1")
    end
  end
end
