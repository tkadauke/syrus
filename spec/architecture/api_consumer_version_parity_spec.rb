require "rails_helper"

RSpec.describe "API consumer version parity" do
  it "keeps the server, web, desktop, and CLI on the same JSON API version" do
    constants = {
      server: [ "app/lib/api_version.rb", /CURRENT\s*=\s*(?<version>\d+)/ ],
      web: [ "app/frontend/api/version.ts", /EXPECTED_API_VERSION\s*=\s*(?<version>\d+)/ ],
      desktop: [ "desktop/electron/apiVersion.ts", /EXPECTED_API_VERSION\s*=\s*(?<version>\d+)/ ],
      cli: [ "cli/pkg/api/client.go", /ExpectedAPIVersion\s*=\s*(?<version>\d+)/ ]
    }.transform_values do |path, pattern|
      source = Rails.root.join(path).read
      match = source.match(pattern)
      expect(match).to be_present, "Could not read the API version constant from #{path}"
      match[:version].to_i
    end

    expect(constants.values.uniq).to eq([ ApiVersion::CURRENT ]), -> {
      "JSON API versions differ: #{constants.map { |consumer, version| "#{consumer}=#{version}" }.join(", ")}"
    }
  end
end
