require "rails_helper"
require "yaml"

# A YAML merge key is shallow: a service that merges `*app` and then declares
# its own `environment:` replaces the anchor's environment wholesale. That
# silently dropped SYRUS_BACKUP_ROOT from the one-shot setup service, whose
# `bash -u` script then aborted with "unbound variable", so a fresh Compose
# install could never start. These examples hold every service built on the
# shared app config to the full shared environment.
RSpec.describe "docker-compose.yml shared environment" do
  let(:source) { Rails.root.join("docker-compose.yml").read }
  let(:compose) { YAML.safe_load(source, aliases: true) }
  let(:shared_env) { compose.fetch("x-app").fetch("environment") }
  let(:app_services) do
    # Identify services built on the shared app config by their image default,
    # which only the `x-app` anchor supplies.
    app_image = compose.fetch("x-app").fetch("image")
    compose.fetch("services").select { |_name, service| service["image"] == app_image }
  end

  it "covers the Rails services" do
    expect(app_services.keys).to include("setup", "web", "worker", "preview", "plugin-installer")
  end

  it "gives every app service every shared variable with the shared value" do
    expect(shared_env).to include("SYRUS_BACKUP_ROOT", "SEARCH_DATABASE_PATH", "SYRUS_PLUGIN_PATH")

    app_services.each do |name, service|
      expect(service.fetch("environment")).to include(shared_env), "#{name} lost shared environment variables"
    end
  end

  it "defines every variable the setup script dereferences" do
    script = compose.dig("services", "setup", "command").last
    referenced = script.scan(/\$\$\{?([A-Z][A-Z0-9_]*)/).flatten.uniq
    # install.sh writes SYRUS_DATA_ROOT into the env_file every service reads.
    env_file = Rails.root.join("compose.env.example").read.scan(/^([A-Z][A-Z0-9_]*)=/).flatten

    expect(referenced - env_file - compose.dig("services", "setup", "environment").keys).to be_empty
  end
end
