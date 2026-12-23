require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe Ios::Ecosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "ios", provider: "Ios::Ecosystem",
    contexts: -> { { detect_prepare: Syrus::Plugin::Context::RepoContext.new(repo_path: Rails.root.to_s) } },
    decline_contexts: -> { { detect_prepare: Syrus::Plugin::Context::RepoContext.new(repo_path: nil) } }
end

RSpec.describe Ios::XcodebuildEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "ios", provider: "Ios::XcodebuildEcosystem",
    contexts: -> { { grader_types: Syrus::Plugin::Context::GraderContext.new(config: valid_config, default_failures: "fail") } },
    decline_contexts: -> { { grader_types: Syrus::Plugin::Context::GraderContext.new } }

  def valid_config
    { "project" => "App.xcodeproj", "scheme" => "App" }
  end
end

RSpec.describe Ios::SwiftpmEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "ios", provider: "Ios::SwiftpmEcosystem",
    contexts: -> { { grader_types: Syrus::Plugin::Context::GraderContext.new(config: {}, default_failures: "fail") } },
    decline_contexts: -> { { grader_types: Syrus::Plugin::Context::GraderContext.new } }
end

RSpec.describe Ios::ZealotEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "ios", provider: "Ios::ZealotEcosystem",
    contexts: -> { { deploy_types: Syrus::Plugin::Context::DeployContext.new(config: valid_config) } },
    decline_contexts: -> { { deploy_types: Syrus::Plugin::Context::DeployContext.new } }

  def valid_config
    { "type" => "zealot_ios", "project" => "App.xcodeproj", "scheme" => "App" }
  end
end

RSpec.describe Ios::IosBetaEcosystem do
  subject { described_class }

  it_behaves_like "a valid ecosystem provider",
    plugin: "ios", provider: "Ios::IosBetaEcosystem",
    contexts: -> { { deploy_types: Syrus::Plugin::Context::DeployContext.new(config: valid_config) } },
    decline_contexts: -> { { deploy_types: Syrus::Plugin::Context::DeployContext.new } }

  def valid_config
    { "type" => "ios_beta", "destination" => "testflight", "platforms" => %w[ios macos], "project" => "App.xcodeproj", "scheme" => "App" }
  end
end
