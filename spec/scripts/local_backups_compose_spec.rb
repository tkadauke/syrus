require "rails_helper"
require "yaml"

RSpec.describe "Local Backups Compose storage" do
  let(:compose) { Rails.root.join("docker-compose.yml").read }

  it "uses a dedicated host-visible mount with web read-only and worker read-write" do
    services = YAML.safe_load(compose, aliases: true).fetch("services")
    path = "${SYRUS_BACKUP_HOST_PATH:-./local-backups}:/home/rails/.syrus-backups"
    expected = { "setup" => [ path ], "worker" => [ path ], "web" => [ "#{path}:ro" ] }
    expect(services.keys).to include(*expected.keys)
    services.each do |name, service|
      volumes = Array(service["volumes"]).grep(/SYRUS_BACKUP_HOST_PATH/)
      expect(volumes).to eq(expected.fetch(name, [])), "Unexpected backup access for #{name}"
    end
  end


  it "maps one host path into every backup consumer with role-appropriate permissions" do
    parsed = YAML.safe_load(compose, aliases: true)
    mounts = %w[setup web worker].to_h do |service|
      volume = parsed.fetch("services").fetch(service).fetch("volumes")
        .find { |entry| entry.include?("SYRUS_BACKUP_HOST_PATH") }
      match = /\A(.+):(\/[^:]+)(?::(ro))?\z/.match(volume)
      [ service, match.captures ]
    end

    expect(mounts.values.map(&:first).uniq).to eq([ "${SYRUS_BACKUP_HOST_PATH:-./local-backups}" ])
    expect(mounts.values.map { |parts| parts.fetch(1) }.uniq).to eq([ "/home/rails/.syrus-backups" ])
    expect(mounts.fetch("web").fetch(2)).to eq("ro")
    expect(mounts.fetch("setup").fetch(2)).to be_nil
    expect(mounts.fetch("worker").fetch(2)).to be_nil
  end
end
