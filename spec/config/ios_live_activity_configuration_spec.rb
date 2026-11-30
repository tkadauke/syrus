require "rails_helper"
require "rexml/document"
require "yaml"

RSpec.describe "iOS extension configuration" do
  it "declares the WidgetKit extension point required to install the app extension" do
    plist = REXML::Document.new(Rails.root.join("ios/SyrusLiveActivity/Info.plist").read)
    extension = REXML::XPath.first(plist, "/plist/dict/key[. = 'NSExtension']/following-sibling::dict[1]")
    extension_point = REXML::XPath.first(
      extension,
      "key[. = 'NSExtensionPointIdentifier']/following-sibling::string[1]"
    )

    expect(extension_point&.text).to eq("com.apple.widgetkit-extension")
  end

  it "embeds every extension in the main app target" do
    project = YAML.safe_load(Rails.root.join("ios/project.yml").read, aliases: true)
    dependencies = project.dig("targets", "Syrus", "dependencies")

    expect(dependencies).to include(
      { "target" => "SyrusLiveActivity" },
      { "target" => "SyrusWidgets" },
      { "target" => "SyrusShare", "embed" => true }
    )
  end
end
