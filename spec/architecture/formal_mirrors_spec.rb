require "rails_helper"
require "tmpdir"
require Rails.root.join("lib/syrus/formal_mirrors")

# Drift detection for the Lean models (formal/INTEGRATION.md, layer 2): when a
# Ruby method a model mirrors changes, the model may no longer describe the
# code. Review the model in the same change, then run
# `bin/formal-mirrors --update` to record the new hash.
RSpec.describe "Lean model mirrors" do
  let(:root) { Rails.root }
  let(:mirrors) { Syrus::FormalMirrors.mirrors(root) }

  it "names only models that exist" do
    missing = mirrors.map(&:model_path).uniq.reject { |model| root.join(model).file? }

    expect(missing).to be_empty, "a mirrors.yml names models that do not exist: #{missing.join(', ')}"
  end

  it "matches every mirrored method's source" do
    stale_mirrors = Syrus::FormalMirrors.stale(root)
    stale = stale_mirrors.map do |mirror|
      "#{mirror.finding_label} may be stale: #{mirror.label} #{Syrus::FormalMirrors.current_sha(root, mirror) ? 'changed' : 'was not found'}"
    end
    checks = Syrus::FormalMirrors.conformance_checks(root, stale_mirrors).map do |model, spec|
      spec ? "#{model}: run #{spec}" : "#{model}: no conformance check, review it by hand"
    end

    expect(stale).to be_empty, <<~MESSAGE
      #{stale.join("\n")}
      #{checks.join("\n")}
      Review each model against the changed code and update it if the behaviour it describes changed.
      Then run bin/formal-mirrors --update: it runs those conformance specs and records the new hashes
      only if they pass. If formal/ changes too, run bin/check-formal.
    MESSAGE
  end

  describe Syrus::FormalMirrors do
    around do |example|
      Dir.mktmpdir do |dir|
        @dir = Pathname.new(dir)
        @dir.join("formal").mkpath
        @dir.join("app").mkpath
        example.run
      end
    end

    def write_source(body)
      @dir.join("app/widget.rb").write(<<~RUBY)
        module Outer
          class Widget
            def spin = #{body}
            def self.make = new
          end
          class Other
            def spin = :other
          end
        end
      RUBY
    end

    def write_manifest(sha: nil, method: "spin", owner: "Widget", constant: nil)
      method = nil if constant
      @dir.join("formal/mirrors.yml").write({ "models" => [ { "model" => "Widget.lean", "mirrors" => [
        { "path" => "app/widget.rb", "owner" => owner, "method" => method, "constant" => constant, "sha" => sha }.compact
      ] } ] }.to_yaml)
    end

    # A model that reads a lookup table mirrors the constant itself.
    it "hashes a mirrored constant and notices when its value changes" do
      @dir.join("app/widget.rb").write("module Outer\n  class Widget\n    SPEEDS = %i[fast].freeze\n  end\nend\n")
      write_manifest(constant: "SPEEDS")
      described_class.update!(@dir)
      mirror = described_class.mirrors(@dir).first
      expect(mirror.label).to eq("Widget::SPEEDS (app/widget.rb)")
      expect(described_class.current_sha(@dir, mirror)).to eq(mirror.sha)

      @dir.join("app/widget.rb").write("module Outer\n  class Widget\n    SPEEDS = %i[fast slow].freeze\n  end\nend\n")
      expect(described_class.current_sha(@dir, mirror)).not_to eq(mirror.sha)
    end

    it "attributes a method inside `Name = Data.define do` to Name, not the module around it" do
      @dir.join("app/widget.rb").write(<<~RUBY)
        module Health
          Status = Data.define(:state) do
            def healthy? = state == :ok
          end

          def healthy?(name) = name == :all_good
        end
      RUBY
      write_manifest(owner: "Health", method: "healthy?")
      outer = described_class.method_source(@dir.join("app/widget.rb"), "Health", "healthy?")
      inner = described_class.method_source(@dir.join("app/widget.rb"), "Status", "healthy?")

      expect(outer).to include("def healthy?(name)")
      expect(inner).to include("state == :ok")
    end

    # Models of the Go CLI and the TypeScript desktop and web code mirror a
    # function by name.
    it "hashes a Go or TypeScript function from its declaration to its closing brace" do
      @dir.join("app/policy.ts").write(<<~TS)
        export function decideWindowOpen(url: string): Decision {
          if (url.startsWith("https://")) { return { action: "allow" } }
          return { action: "deny" }
        }
        export const other = () => { return 1 }
      TS
      @dir.join("app/checkout.go").write(<<~GO)
        package cmd

        func (c *Checkout) hooksAllowed(kind string) bool {
        	if kind == "trusted" { return true }
        	return false
        }
      GO
      @dir.join("formal/mirrors.yml").write({ "models" => [ { "model" => "Widget.lean", "mirrors" => [
        { "path" => "app/policy.ts", "function" => "decideWindowOpen" },
        { "path" => "app/checkout.go", "function" => "hooksAllowed" }
      ] } ] }.to_yaml)
      ts, go = described_class.mirrors(@dir)

      expect(ts.label).to eq("decideWindowOpen() (app/policy.ts)")
      expect(described_class.function_source(@dir.join("app/policy.ts"), "decideWindowOpen")).to end_with("return { action: \"deny\" }\n}")
      expect(described_class.function_source(@dir.join("app/checkout.go"), "hooksAllowed")).to end_with("return false\n}")
      before = described_class.current_sha(@dir, go)
      @dir.join("app/checkout.go").write(@dir.join("app/checkout.go").read.sub("return false", "return true"))
      expect(described_class.current_sha(@dir, go)).not_to eq(before)
      expect(described_class.current_sha(@dir, ts)).to be_present
    end

    it "keeps Go and TypeScript function mirrors stale until their hashes are updated" do
      @dir.join("app/policy.ts").write("export const decide = () => {\n  return true\n}\n")
      @dir.join("app/checkout.go").write("package cmd\n\nfunc (c *Checkout) allowed() bool {\n\treturn true\n}\n")
      @dir.join("formal/mirrors.yml").write({ "models" => [ { "model" => "Widget.lean", "mirrors" => [
        { "path" => "app/policy.ts", "function" => "decide" },
        { "path" => "app/checkout.go", "function" => "allowed" }
      ] } ] }.to_yaml)
      described_class.update!(@dir)

      @dir.join("app/policy.ts").write("export const decide = () => {\n  return false\n}\n")
      @dir.join("app/checkout.go").write("package cmd\n\nfunc (c Checkout) allowed() bool {\n\treturn true\n}\n")

      expect(described_class.stale(@dir).map(&:function)).to contain_exactly("decide", "allowed")
      described_class.update!(@dir)
      expect(described_class.stale(@dir)).to be_empty
    end

    describe "spans of Go and TypeScript functions" do
      def span(source, name)
        @dir.join("app/code.ts").write(source)
        described_class.function_source(@dir.join("app/code.ts"), name)
      end

      it "skips a destructured parameter list to reach the body" do
        source = "export function createWindow({ url, guard = {} }: Options) {\n  return guard\n}\nfunction next() {}\n"
        expect(span(source, "createWindow")).to end_with("return guard\n}")
      end

      it "ends a brace-less const at its semicolon or its last indented line" do
        source = "export const GRACE_MS = 1500;\nexport const pick = (a: number) =>\n  a + 1\nexport function after() {}\n"
        expect(span(source, "GRACE_MS")).to eq("export const GRACE_MS = 1500;")
        expect(span(source, "pick")).to eq("export const pick = (a: number) =>\n  a + 1")
      end

      it "finds a method of a TypeScript class as Class.method" do
        source = "export class CableClient {\n  private deliver(event: Event): void {\n    this.send(event)\n  }\n}\n"
        expect(span(source, "CableClient.deliver")).to eq("  private deliver(event: Event): void {\n    this.send(event)\n  }")
      end

      it "reads sources as UTF-8 whatever the locale" do
        source = "export function greet() {\n  return \"Grüße\"\n}\n"
        expect(span(source, "greet")).to include("Grüße")
      end

      it "finds a Go var" do
        @dir.join("app/code.go").write("var allowedKinds = map[string]bool{\n\t\"issue\": true,\n}\n\nfunc other() {}\n")
        expect(described_class.function_source(@dir.join("app/code.go"), "allowedKinds")).to end_with("\"issue\": true,\n}")
      end
    end

    it "refuses a function: mirror of a Ruby file" do
      @dir.join("formal/mirrors.yml").write({ "models" => [ { "model" => "Widget.lean", "mirrors" => [
        { "path" => "app/widget.rb", "function" => "spin" }
      ] } ] }.to_yaml)

      expect { described_class.mirrors(@dir) }.to raise_error(ArgumentError, /for Go and TypeScript/)
    end

    it "refuses a mirror that names both a method and a constant" do
      write_source(":fast")
      @dir.join("formal/mirrors.yml").write({ "models" => [ { "model" => "Widget.lean", "mirrors" => [
        { "path" => "app/widget.rb", "owner" => "Widget", "method" => "spin", "constant" => "SPEEDS" }
      ] } ] }.to_yaml)

      expect { described_class.mirrors(@dir) }.to raise_error(ArgumentError, /exactly one of method:, constant: and function:/)
    end

    it "detects a change to the mirrored method and records the new hash on update" do
      write_source(":fast")
      write_manifest
      described_class.update!(@dir)
      recorded = described_class.mirrors(@dir).first.sha

      write_source(":slow")
      expect(described_class.current_sha(@dir, described_class.mirrors(@dir).first)).not_to eq(recorded)

      expect(described_class.update!(@dir).map(&:method)).to eq([ "spin" ])
      expect(described_class.current_sha(@dir, described_class.mirrors(@dir).first)).to eq(described_class.mirrors(@dir).first.sha)
    end

    # The manifests carry hand-written folded notes; update! re-dumped the
    # whole document, rewriting every manifest it touched.
    it "rewrites only the sha lines on update and leaves an up-to-date manifest untouched" do
      write_source(":fast")
      write_manifest
      described_class.update!(@dir)
      sha = described_class.mirrors(@dir).first.sha
      manifest = @dir.join("formal/mirrors.yml")
      manifest.write(<<~YAML)
        # A hand-written header.
        models:
        - model: Widget.lean
          mirrors:
          - path: app/widget.rb
            owner: Widget
            method: spin
            sha: #{sha}
          conformance:
            mode: none
            reason: >
              A folded note
              over two lines.
      YAML
      before = manifest.read
      mtime = manifest.mtime

      expect(described_class.update!(@dir)).to be_empty
      expect(manifest.read).to eq(before)
      expect(manifest.mtime).to eq(mtime)

      write_source(":slow")
      expect(described_class.update!(@dir).map(&:method)).to eq([ "spin" ])
      new_sha = described_class.mirrors(@dir).first.sha
      expect(new_sha).not_to eq(sha)
      expect(manifest.read).to eq(before.sub("sha: #{sha}", "sha: #{new_sha}"))
    end

    it "picks the method of the named class, not a same-named one elsewhere" do
      write_source(":fast")
      write_manifest
      widget = described_class.current_sha(@dir, described_class.mirrors(@dir).first)
      write_manifest(owner: "Other")

      expect(described_class.current_sha(@dir, described_class.mirrors(@dir).first)).not_to eq(widget)
    end

    it "finds singleton methods by a self. prefix" do
      write_source(":fast")
      write_manifest(method: "self.make")

      expect(described_class.current_sha(@dir, described_class.mirrors(@dir).first)).to be_present
    end

    # A plugin's models leave with the plugin (formal/PLUGINS.md): its
    # manifest lives in plugins/<name>/formal/, with source paths relative to
    # the plugin root and model names relative to that directory.
    def write_plugin(name, body: ":fast", per_model: false)
      plugin = @dir.join("plugins", name)
      plugin.join("app").mkpath
      plugin.join("formal").mkpath
      plugin.join("app/gizmo.rb").write("class Gizmo\n  def turn = #{body}\nend\n")
      manifest = per_model ? plugin.join("formal/mirrors/GizmoModel_Gizmo.yml") : plugin.join("formal/mirrors.yml")
      manifest.dirname.mkpath
      manifest.write({ "models" => [ { "model" => "GizmoModel/Gizmo.lean", "mirrors" => [
        { "path" => "app/gizmo.rb", "owner" => "Gizmo", "method" => "turn" }
      ] } ] }.to_yaml)
      plugin
    end

    it "retains the per-model manifest path for core and plugin findings" do
      write_source(":fast")
      @dir.join("formal/mirrors").mkpath
      @dir.join("formal/mirrors/Widget.yml").write({ "models" => [ { "model" => "Widget.lean", "mirrors" => [
        { "path" => "app/widget.rb", "owner" => "Widget", "method" => "spin" }
      ] } ] }.to_yaml)
      write_plugin("gizmos", per_model: true)

      core, plugin = described_class.mirrors(@dir)

      expect(core).to have_attributes(manifest_path: "formal/mirrors/Widget.yml",
                                      finding_label: "Widget.lean (formal/mirrors/Widget.yml)")
      expect(plugin).to have_attributes(manifest_path: "plugins/gizmos/formal/mirrors/GizmoModel_Gizmo.yml",
                                        finding_label: "GizmoModel/Gizmo.lean (plugins/gizmos/formal/mirrors/GizmoModel_Gizmo.yml)")
    end

    it "reads each plugin's manifest relative to that plugin" do
      write_source(":fast")
      write_manifest
      write_plugin("gizmos")

      plugin_mirror = described_class.mirrors(@dir).find { |mirror| mirror.owner == "Gizmo" }

      expect(plugin_mirror).to have_attributes(source_path: "plugins/gizmos/app/gizmo.rb",
                                               model_path: "plugins/gizmos/formal/GizmoModel/Gizmo.lean")
      expect(described_class.current_sha(@dir, plugin_mirror)).to be_present
    end

    it "lets a plugin model explicitly mirror a core method" do
      write_source(":fast")
      write_manifest
      plugin = write_plugin("gizmos")
      manifest = plugin.join("formal/mirrors.yml")
      data = YAML.safe_load_file(manifest)
      data.dig("models", 0, "mirrors", 0).merge!("path" => "app/widget.rb", "owner" => "Widget", "method" => "spin", "scope" => "core")
      manifest.write(data.to_yaml)

      plugin_mirror = described_class.mirrors(@dir).find { |mirror| mirror.base.include?("gizmos") }

      expect(plugin_mirror).to have_attributes(source_path: "app/widget.rb", scope: "core")
      expect(described_class.current_sha(@dir, plugin_mirror)).to be_present
    end

    it "records plugin hashes in the plugin's own manifest and keeps its header" do
      write_source(":fast")
      write_manifest
      plugin = write_plugin("gizmos")
      plugin.join("formal/mirrors.yml").write("# gizmo models\n" + plugin.join("formal/mirrors.yml").read)

      described_class.update!(@dir)

      plugin_manifest = plugin.join("formal/mirrors.yml").read
      expect(plugin_manifest).to start_with("# gizmo models\n")
      expect(YAML.safe_load(plugin_manifest).dig("models", 0, "mirrors", 0, "sha")).to be_present
      expect(@dir.join("formal/mirrors.yml").read).not_to include("Gizmo")
    end

    it "finds nothing of a deleted plugin" do
      write_source(":fast")
      write_manifest
      plugin = write_plugin("gizmos")
      described_class.update!(@dir)

      FileUtils.rm_rf(plugin)

      expect(described_class.mirrors(@dir).map(&:owner)).to eq([ "Widget" ])
      expect(described_class.update!(@dir)).to be_empty
    end

    it "names the conformance spec that checks each stale model, or none for a model without one" do
      write_source(":fast")
      @dir.join("formal/mirrors.yml").write({ "models" => [
        { "model" => "Widget.lean", "mirrors" => [ { "path" => "app/widget.rb", "owner" => "Widget", "method" => "spin" } ],
          "conformance" => { "mode" => "fixture", "oracle" => "widget", "spec" => "spec/formal/widget_spec.rb" } },
        { "model" => "Maker.lean", "mirrors" => [ { "path" => "app/widget.rb", "owner" => "Widget", "method" => "self.make" } ] }
      ] }.to_yaml)

      stale = described_class.stale(@dir)

      expect(stale.map(&:model)).to contain_exactly("Widget.lean", "Maker.lean")
      expect(described_class.conformance_checks(@dir, stale)).to eq(
        "formal/SyrusModel/Widget.lean" => "spec/formal/widget_spec.rb", "formal/SyrusModel/Maker.lean" => nil
      )
      described_class.update!(@dir)
      expect(described_class.stale(@dir)).to be_empty
    end

    it "reports a mirrored method that no longer exists" do
      write_source(":fast")
      write_manifest(method: "renamed")

      expect(described_class.current_sha(@dir, described_class.mirrors(@dir).first)).to be_nil
      expect { described_class.update!(@dir) }.to raise_error(ArgumentError, /not found/)
    end
  end
end
