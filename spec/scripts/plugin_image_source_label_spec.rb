require "rails_helper"

# GHCR grants a workflow's GITHUB_TOKEN access to a package only when the
# package is linked to the repository. A plugin image first pushed by hand
# without the source label is unlinked, and the next release then dies on
# "denied: permission_denied: write_package" after its whole build.
RSpec.describe "plugin container images" do
  source_label = 'LABEL org.opencontainers.image.source="https://github.com/tkadauke/syrus"'
  dockerfiles = Dir[Rails.root.join("plugins/*/container/Dockerfile")].sort

  it "exist" do
    expect(dockerfiles).not_to be_empty
  end

  dockerfiles.each do |path|
    it "retries every download in #{Pathname(path).relative_path_from(Rails.root)}" do
      File.read(path).scan(/^.*\bcurl -[A-Za-z]*f[A-Za-z]* .*$/).each do |line|
        expect(line).to include("--retry 5 --retry-all-errors"), "download without retries: #{line.strip}"
      end
    end


    it "labels the final stage of #{Pathname(path).relative_path_from(Rails.root)} with the repository" do
      final_stage = File.read(path).split(/^FROM /).last

      expect(final_stage).to include(source_label)
    end
  end
end
