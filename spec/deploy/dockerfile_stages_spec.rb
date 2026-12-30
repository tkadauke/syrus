# frozen_string_literal: true

require_relative "deploy_helper"

RSpec.describe Deploy::DockerfileStages do
  let(:dockerfile) do
    <<~DOCKERFILE
      ARG RUBY_VERSION=3.4
      FROM ruby:${RUBY_VERSION} AS base
      RUN apt-get install -y \\
            curl git
      FROM base AS build
      COPY . .
      FROM debian AS runtime
      RUN echo runtime
      FROM base AS tools
      # comments never matter
      COPY --from=runtime /opt /opt
      COPY <<'EOF2' /usr/local/bin/helper
      echo helper
      EOF2
      FROM tools AS final
      COPY --from=build /rails /rails
    DOCKERFILE
  end

  def stages(text) = described_class.new(text)

  # The self-hosted image runner has no locale, so Ruby's default external
  # encoding is US-ASCII there and the Dockerfile's em-dash comments broke
  # every --from-github deploy build.
  it "reads a Dockerfile as UTF-8 under a US-ASCII default encoding" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "Dockerfile")
      File.write(path, "FROM debian AS base\n# a comment \u2014 not ASCII\nCOPY <<'EOF' /x\nalso \u2014 here\nEOF\nFROM base AS final\n")
      previous = Encoding.default_external
      begin
        Encoding.default_external = Encoding::US_ASCII
        expect(described_class.from_file(path).closure("final").map(&:name)).to eq(%w[base final])
      ensure
        Encoding.default_external = previous
      end
    end
  end

  it "installs and tests the GitHub CLI in standard worker dependencies" do
    dockerfile = File.read(File.expand_path("../../Dockerfile", __dir__))
    worker = dockerfile.split(/^FROM .* AS worker-deps$/).fetch(1).split(/^FROM /).first
    expect(worker).to match(/apt-get install[^&]*\bgh\b[^&]*&& gh --version/)
  end

  it "reads the repository's own Dockerfile under a US-ASCII default encoding" do
    previous = Encoding.default_external
    begin
      Encoding.default_external = Encoding::US_ASCII
      expect { described_class.from_file(File.expand_path("../../Dockerfile", __dir__)).closure("worker-dev") }.not_to raise_error
    ensure
      Encoding.default_external = previous
    end
  end

  it "makes the deploy entry points default to UTF-8 before loading anything" do
    %w[bin/deploy bin/build-deploy-images].each do |script|
      source = File.read(File.expand_path("../../#{script}", __dir__))
      expect(source.index("Encoding.default_external = Encoding::UTF_8")).to be < source.index("require_relative \"../lib/deploy/")
    end
  end

  it "follows FROM and COPY --from to the stages a target is built from" do
    expect(stages(dockerfile).closure("tools").map(&:name)).to eq(%w[base runtime tools])
    expect(stages(dockerfile).closure("final").map(&:name)).to eq(%w[base build runtime tools final])
  end

  it "ignores changes to stages the target never reaches, and to comments" do
    original = stages(dockerfile).digest("tools")

    expect(stages(dockerfile.sub("COPY . .", "COPY app/ ./app/")).digest("tools")).to eq(original)
    expect(stages(dockerfile.sub("# comments never matter", "# reworded")).digest("tools")).to eq(original)
    expect(stages(dockerfile.sub("            curl git", "            curl  git")).digest("tools")).to eq(original)
  end

  it "changes when the target's own inputs, a dependency, a heredoc, or a global ARG change" do
    original = stages(dockerfile).digest("tools")

    expect(stages(dockerfile.sub("curl git", "curl git jq")).digest("tools")).not_to eq(original)
    expect(stages(dockerfile.sub("echo runtime", "echo other")).digest("tools")).not_to eq(original)
    expect(stages(dockerfile.sub("echo helper", "echo changed")).digest("tools")).not_to eq(original)
    expect(stages(dockerfile.sub("RUBY_VERSION=3.4", "RUBY_VERSION=3.5")).digest("tools")).not_to eq(original)
  end

  it "keeps the real worker toolchain separate from the application code" do
    real = described_class.from_file(File.join(DeploySpec::ROOT, "Dockerfile"))

    expect(real.closure("worker-deps").map(&:name)).not_to include("build", "cli-build", "app")
    expect(real.closure("worker-deps").map(&:name)).to include("muse-runtime")
    expect(real.closure("app").map(&:name)).to include("muse-runtime")
  end

  it "refuses an unknown stage" do
    expect { stages(dockerfile).closure("nope") }.to raise_error(ArgumentError, /unknown Dockerfile stage/)
  end
end
