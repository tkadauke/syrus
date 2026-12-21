require "rails_helper"
require Rails.root.join("lib/syrus/formal_coverage")

RSpec.describe "Discord formal coverage registry" do
  it "discovers inbound replay as an independent coverage item" do
    formal_dir = Rails.root.join("plugins/discord/formal")
    item_path = formal_dir.join("coverage/items/discord-inbound-replay-once.json")
    coverage = Syrus::FormalCoverage.load_plugin(formal_dir)

    expect(item_path).to exist
    expect(JSON.parse(item_path.read).fetch("id")).to eq("discord-inbound-replay-once")
    expect(coverage.fetch("items").map { |item| item.fetch("id") }).to include("discord-inbound-replay-once")
  end
end
