require "rails_helper"

# Ruby cannot unload a constant tree, so a disabled plugin can only be kept
# *out* of the load, never taken back out of it. Skipping eager load is that,
# and it stays autoloadable so enabling needs no restart.
RSpec.describe Syrus::PluginEagerLoad do
  let(:loader) { instance_double(Zeitwerk::Loader) }
  let(:root) { Pathname.new("/app") }
  let(:plugin_roots) { Syrus::PluginRoots.new(application_root: root, external_path: nil, synced_path: nil) }

  def dirs(*paths)
    allow(plugin_roots).to receive(:resolve).and_call_original
    allow(loader).to receive(:dirs).and_return(paths)
    allow(loader).to receive(:do_not_eager_load)
  end

  it "excludes every directory under a disabled plugin" do
    dirs("/app/plugins/terminal/app/models", "/app/plugins/terminal/app/services", "/app/app/models")

    allow(plugin_roots).to receive(:resolve).with("terminal").and_return(root.join("plugins/terminal"))
    excluded = described_class.apply!(loader: loader, plugin_roots:, names: [ "terminal" ])

    expect(excluded).to contain_exactly("/app/plugins/terminal/app/models", "/app/plugins/terminal/app/services")
    excluded.each { |dir| expect(loader).to have_received(:do_not_eager_load).with(dir) }
  end

  it "leaves core and enabled plugins alone" do
    dirs("/app/app/models", "/app/plugins/mockups/app/services")

    allow(plugin_roots).to receive(:resolve).with("terminal").and_return(root.join("plugins/terminal"))
    expect(described_class.apply!(loader: loader, plugin_roots:, names: [ "terminal" ])).to be_empty
    expect(loader).not_to have_received(:do_not_eager_load)
  end

  # A plugin named as a prefix of another must not drag it along.
  it "does not match a plugin whose name merely prefixes the directory" do
    dirs("/app/plugins/terminal_extras/app/models")

    allow(plugin_roots).to receive(:resolve).with("terminal").and_return(root.join("plugins/terminal"))
    expect(described_class.apply!(loader: loader, plugin_roots:, names: [ "terminal" ])).to be_empty
  end

  it "does nothing when every plugin is enabled" do
    allow(loader).to receive(:dirs)

    expect(described_class.apply!(loader: loader, plugin_roots:, names: [])).to eq([])
    expect(loader).not_to have_received(:dirs)
  end

  # Withholding code because a database lookup failed would turn an unavailable
  # database into missing behaviour.
  it "eager loads everything when the enabled set cannot be read" do
    # The read that actually fails on a fresh or broken database.
    allow(Syrus::PluginRegistry).to receive(:plugin_records_by_name).and_raise(ActiveRecord::StatementInvalid.new("no such table"))

    expect(Syrus::PluginRegistry.eager_load_skippable_plugin_names).to eq([])
  end
end
