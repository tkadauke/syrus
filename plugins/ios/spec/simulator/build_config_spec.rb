require "rails_helper"
require "tmpdir"

RSpec.describe Ios::Simulator::BuildConfig do
  def resolve(files, options = {})
    Dir.mktmpdir do |dir|
      files.each { |f, c| FileUtils.mkdir_p(File.dirname(File.join(dir, f))); File.write(File.join(dir, f), c) }
      described_class.resolve(dir, options).then { |plan| [ plan, dir ] }
    end
  end

  it "builds a single Xcode container one directory below the root" do
    plan, dir = resolve({ "ios/App.xcodeproj/project.pbxproj" => "" }, "scheme" => "App")

    expect(plan.container_flags).to eq([ "-project", File.join(dir, "ios/App.xcodeproj") ])
  end

  it "builds a Swift package app without a container" do
    plan, = resolve({ "Package.swift" => ".iOSApplication(" }, "scheme" => "App")

    expect(plan.container_flags).to eq([])
    expect(plan.scheme).to eq("App")
  end

  it "rejects container overrides in extra arguments" do
    expect { resolve({ "Package.swift" => "" }, "scheme" => "App", "args" => [ "-project", "../Other.xcodeproj" ]) }
      .to raise_error(Ios::Simulator::InvalidConfiguration, /container in args/)
  end

  it "reports a missing scheme as invalid configuration" do
    expect { resolve({ "Package.swift" => ".iOSApplication(" }) }.to raise_error(Ios::Simulator::InvalidConfiguration)
  end
end
