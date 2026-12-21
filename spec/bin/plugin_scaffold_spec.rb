require "rails_helper"
require "open3"
require "find"
require "generators/syrus/plugin/plugin_generator"

RSpec.describe "plugin scaffold acceptance", :aggregate_failures do
  before(:context) do
    @cli_build_directory = Dir.mktmpdir("plugin-scaffold-cli")
    @cli_binary = build_cli(@cli_build_directory)
  end

  after(:context) do
    FileUtils.remove_entry(@cli_build_directory)
  end

  def build_cli(directory)
    binary = Pathname.new(directory).join("syrus")
    output, status = Open3.capture2e(
      { "GOWORK" => "off" }, *Syrus::SurfaceCatalogs.go_command,
      "build", "-o", binary.to_s, ".", chdir: Rails.root.join("cli").to_s
    )
    raise output unless status.success?
    binary
  end

  def generate(binary, directory, *flags, version: "0.1.0")
    output, status = Open3.capture2e(binary.to_s, "plugin", "new", "sample_plugin", "--path", directory.to_s,
      "--syrus-version", version, *flags)
    raise output unless status.success?
    output
  end

  def files(root)
    Find.find(root).select { |path| File.file?(path) }
      .to_h { |path| [ Pathname.new(path).relative_path_from(root).to_s, File.binread(path) ] }
  end

  def expect_optional_surfaces(plugin, flags)
    expect(plugin.join("frontend/entry.tsx").exist?).to eq(flags.include?("--frontend"))
    expect(plugin.join("app/models/sample_plugin/widget.rb").exist?).to eq(flags.include?("--model"))
    expect(plugin.join("db/migrate/20200101000000_create_sample_plugin_widgets.rb").exist?).to eq(flags.include?("--model"))
    expect(plugin.join("app/services/sample_plugin/cli/hello.rb").exist?).to eq(flags.include?("--cli"))
  end

  def expect_plugin_test_to_pass(plugin)
    output, status = Open3.capture2e(
      {
        "SYRUS_PLUGIN_TEST_MODE" => "test",
        "SYRUS_PLUGIN_TEST_JSON" => "1",
        "SYRUS_VERSION" => "0.1.0",
        # Exercise the command as a standalone CLI, without relying on the
        # parent RSpec process to have preloaded the host bundle.
        "BUNDLE_BIN_PATH" => nil,
        "BUNDLE_GEMFILE" => nil,
        "GEM_HOME" => nil,
        "GEM_PATH" => nil,
        "RUBYLIB" => nil,
        "RUBYOPT" => nil
      },
      Rails.root.join("bin/plugin-test").to_s, plugin.to_s, chdir: Rails.root.to_s
    )
    expect(status).to be_success, output
    json_line = output.lines.reverse_each.find { |line| line.strip.present? }
    expect(JSON.parse(json_line)).to include("validation" => "passed", "tests" => "passed")
  end

  # This boots nested Rails hosts twice. Keep it out of the parallel CI pass,
  # where the nested hosts compete with the shard workers; bin/rspec-ci runs
  # ci_only examples afterward in its isolated serial pass.
  it "generates every variant and validates the boundary variants end to end", :ci_only do
    Dir.mktmpdir("plugin-scaffold-acceptance") do |temporary|
      variants = [ [], [ "--frontend" ], [ "--model" ], [ "--cli" ], [ "--frontend", "--model", "--cli" ] ]
      variants.each_with_index do |flags, index|
        plugin = Pathname.new(temporary).join("variant-#{index}/sample_plugin")
        generation_output = generate(@cli_binary, plugin, *flags)
        expect(generation_output).to eq("Created #{plugin}\nRun: cd #{plugin} && syrus plugin test .\n")
        expect_optional_surfaces(plugin, flags)

        # plugin-test boots Rails, loads a fresh schema, validates the complete
        # external-plugin contract, and runs the generated spec. The empty and
        # all-options variants cover both sides of every conditional template;
        # running the same host boot for each single-option subset only repeats
        # those two already-covered paths.
        expect_plugin_test_to_pass(plugin) if flags.empty? || flags.length == 3
      end
    end
  end

  it "keeps the Rails generator byte-identical to the CLI" do
    Dir.mktmpdir("plugin-scaffold-parity") do |temporary|
      root = Pathname.new(temporary)
      cli_plugin = root.join("cli/sample_plugin")
      rails_root = root.join("rails")
      generate(@cli_binary, cli_plugin, "--frontend", "--model", "--cli", version: "v1.2.3")
      described_class = Syrus::Plugin::PluginGenerator
      described_class.start([ "sample_plugin", "--frontend", "--model", "--cli", "--syrus-version", "v1.2.3" ], destination_root: rails_root)

      expect(files(rails_root.join("plugins/sample_plugin"))).to eq(files(cli_plugin))
      expect(cli_plugin.join("sample_plugin.gemspec").read).to include('requires_syrus"] = ">= 1.2.3"')
    end
  end
end
