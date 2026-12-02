require "rails_helper"
require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe "Xcode compilation-cache native fixture", :ci_only do
  let(:fixture) { Pathname(__dir__).join("fixtures/xcode_compilation_cache") }

  it "builds mixed Swift and Objective-C sources cold and warm and runs the binary" do
    skip "native Xcode validation requires macOS" unless RUBY_PLATFORM.include?("darwin")
    skip "Xcode native compilation caching is unavailable" unless cache_supported?

    Dir.mktmpdir("syrus-xcode-cas") do |dir|
      workspace = Pathname(dir).join("fixture")
      FileUtils.cp_r(fixture, workspace)
      derived_data = Pathname(dir).join("DerivedData")
      cas = Pathname(dir).join("cas")
      command = [
        "xcodebuild", "build", "-scheme", "MixedCacheFixture", "-destination", "platform=macOS",
        "-derivedDataPath", derived_data.to_s,
        "COMPILATION_CACHE_ENABLE_CACHING=YES", "COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES",
        "COMPILATION_CACHE_CAS_PATH=#{cas}"
      ]

      cold_output, cold_status = Open3.capture2e(*command, chdir: workspace)
      expect(cold_status).to be_success, cold_output
      expect(cas).to exist
      expect(cas.children).not_to be_empty

      # Force compilation again from the same source path while preserving
      # only the CAS. This exercises a warm cache without claiming that
      # project-source entries are reusable across different checkout paths.
      FileUtils.rm_rf(derived_data)
      warm_output, warm_status = Open3.capture2e(*command, chdir: workspace)
      expect(warm_status).to be_success, warm_output

      binary = derived_data.join("Build/Products/Debug/MixedCacheFixture")
      execution_output, execution_status = Open3.capture2e(binary.to_s)
      expect(execution_status).to be_success
      expect(execution_output).to eq("Swift executable + Objective-C helper\n")
    end
  end

  def cache_supported?
    version, version_status = Open3.capture2e("xcodebuild", "-version")
    help, help_status = Open3.capture2e("xcrun", "swiftc", "-help-hidden")
    major = version[/^Xcode (\d+)/, 1].to_i
    version_status.success? && help_status.success? && major >= 26 && help.include?("-cache-compile-job")
  rescue Errno::ENOENT
    false
  end
end
