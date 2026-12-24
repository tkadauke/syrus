require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe Syrus::Plugin::Ecosystem::DeployPlan do
  let(:command) { Syrus::Plugin::Ecosystem::DeployCommand.new(name: "build", run: "make\n") }

  it "joins the commands into one strict bash script with a banner per command" do
    second = Syrus::Plugin::Ecosystem::DeployCommand.new(name: "ship", run: "make ship")
    script = described_class.new(commands: [ command, second ]).script

    expect(script.lines.first).to eq("set -euo pipefail\n")
    expect(script).to include("printf '%s\\n' \\[deploy\\]\\ build\nmake\n", "printf '%s\\n' \\[deploy\\]\\ ship\nmake ship\n")
    expect(script.index("build")).to be < script.index("ship")
  end

  it "treats command names as data, never as shell" do
    evil = Syrus::Plugin::Ecosystem::DeployCommand.new(name: "x $(touch pwned) `touch pwned2`", run: "true")
    script = described_class.new(commands: [ evil ]).script

    Dir.mktmpdir do |dir|
      out, status = Open3.capture2e("bash", "-c", script, chdir: dir)
      expect(status).to be_success
      expect(out).to include("[deploy] x $(touch pwned) `touch pwned2`")
      expect(Dir.children(dir)).to be_empty
    end
  end

  it "normalizes credentials to handle and delivery, defaulting delivery to env" do
    plan = described_class.new(commands: [ command ],
      credentials: { TOKEN: "tok", KEY: { handle: "p8", delivery: "file" } })

    expect(plan.credentials).to eq("TOKEN" => { "handle" => "tok", "delivery" => "env" },
      "KEY" => { "handle" => "p8", "delivery" => "file" })
  end

  it "rejects empty plans, blank handles and unknown deliveries" do
    expect { described_class.new(commands: []) }.to raise_error(ArgumentError, /at least one command/)
    expect { described_class.new(commands: [ command ], credentials: { "A" => " " }) }.to raise_error(ArgumentError, /no handle/)
    expect { described_class.new(commands: [ command ], credentials: { "A" => { handle: "x", delivery: "argv" } }) }
      .to raise_error(ArgumentError, /delivery/)
  end

  it "keeps the URL a credential is sent to, and rejects one that is not http(s)" do
    plan = described_class.new(commands: [ command ], credentials: { "T" => { handle: "tok", url: "https://apps.example.com/up" } })
    expect(plan.credentials).to eq("T" => { "handle" => "tok", "delivery" => "env", "url" => "https://apps.example.com/up" })

    expect { described_class.new(commands: [ command ], credentials: { "T" => { handle: "tok", url: "ftp://x" } }) }
      .to raise_error(ArgumentError, /url must be an http\(s\) URL/)
  end

  it "rejects a command without a name or run" do
    expect { Syrus::Plugin::Ecosystem::DeployCommand.new(name: "", run: "x") }.to raise_error(ArgumentError)
    expect { Syrus::Plugin::Ecosystem::DeployCommand.new(name: "x", run: " ") }.to raise_error(ArgumentError)
  end
end
