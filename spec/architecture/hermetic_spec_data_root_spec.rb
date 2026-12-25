require "rails_helper"
require "open3"

# spec/support/data_root.rb gives each spec process its own SYRUS_DATA_ROOT
# before Rails boots. Rails boot loads plugins through the plugin boot ledger
# under that root, so an ambient root from the developer's or worker's shell
# would let the suite accumulate boot attempts in a real ledger and quarantine
# plugins. Keep both halves -- the override and the before-boot timing -- from
# quietly disappearing.
RSpec.describe "Hermetic spec data root" do
  it "boots Rails against the per-process spec data root" do
    expect(SPEC_DATA_ROOT.to_s).to start_with(Dir.tmpdir)
    expect(Syrus::PluginBootSafety.default.path.dirname.to_s).to eq(SPEC_DATA_ROOT.to_s)
  end

  it "stores test attachments under the per-process spec data root" do
    expect(ActiveStorage::Blob.service.root.to_s).to eq(SPEC_DATA_ROOT.join("storage").to_s)
  end

  it "is assigned before rails_helper boots the application" do
    rails_helper = Rails.root.join("spec/rails_helper.rb").read

    expect(rails_helper.index("require_relative 'support/data_root'"))
      .to be < rails_helper.index("require_relative '../config/environment'")
  end

  it "ignores an ambient SYRUS_DATA_ROOT exported by the shell" do
    script = <<~RUBY
      require "rspec/core"
      load #{Rails.root.join('spec/support/data_root.rb').to_s.inspect}
      print ENV["SYRUS_DATA_ROOT"]
    RUBY
    output, status = Open3.capture2e(
      { "SYRUS_DATA_ROOT" => "/operator/real/data-root", "TEST_ENV_NUMBER" => "7" },
      RbConfig.ruby, "-e", script
    )

    expect(status).to be_success, output
    expect(output).not_to include("/operator/real/data-root")
    expect(output).to start_with(File.join(Dir.tmpdir, "syrus-spec-data-root", "worker7-"))
  end
end
