require "rails_helper"
require "json"
require "open3"

RSpec.describe "development configuration" do
  def development_hosts(internal_host: nil)
    stdout, stderr, status = Open3.capture3(
      { "RAILS_ENV" => "development", "SYRUS_PREVIEW_INTERNAL_HOST" => internal_host },
      Rails.root.join("bin/rails").to_s,
      "runner",
      'puts JSON.generate(Rails.application.config.hosts.to_a.map(&:to_s))'
    )
    raise stderr unless status.success?

    JSON.parse(stdout.lines.last)
  end

  it "adds the built-in preview hosts while preserving Rails development defaults" do
    hosts = development_hosts

    expect(hosts).to include(".localhost", ".test", "0.0.0.0", "::", "syrus-preview", "preview")
  end

  it "adds the configured preview internal host" do
    expect(development_hosts(internal_host: "custom-preview")).to include("custom-preview")
  end

  def development_server_settings(static_checkout:)
    stdout, stderr, status = Open3.capture3(
      { "RAILS_ENV" => "development", "SYRUS_DEV_STATIC_CHECKOUT" => static_checkout },
      Rails.root.join("bin/rails").to_s,
      "runner",
      "config = Rails.application.config; " \
        "puts JSON.generate(reloading: config.enable_reloading, eager_load: config.eager_load, " \
        "log_level: config.log_level.to_s, verbose_query_logs: config.active_record.verbose_query_logs)"
    )
    raise stderr unless status.success?

    JSON.parse(stdout.lines.last)
  end

  it "keeps code reloading and debug query logs for an interactive development server" do
    expect(development_server_settings(static_checkout: nil)).to include(
      "reloading" => true, "eager_load" => false, "verbose_query_logs" => true
    )
  end

  # CI and isolated grader runs of the E2E suite serve one immutable checkout
  # from a single Rails process; the per-request reload check and debug query
  # logging made that process the suite's bottleneck on a loaded worker.
  it "serves an immutable E2E checkout without reloading or debug query logs" do
    expect(development_server_settings(static_checkout: "1")).to include(
      "reloading" => false, "eager_load" => true, "log_level" => "info", "verbose_query_logs" => false
    )
  end
end
