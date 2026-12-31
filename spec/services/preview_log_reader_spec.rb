require "rails_helper"

RSpec.describe PreviewLogReader do
  let_it_be(:job) { Factories.job_record }

  def configure_logs(paths)
    config = { "preview" => { "start" => "bin/server", "logs" => paths } }
    File.write(File.join(workspace_path, ".syrus.yml"), config.to_yaml)
  end

  def preview_environment(workspace_path, **attrs)
    PreviewEnvironment.create!({
      job: job,
      state: "running",
      workspace_path: workspace_path,
      expires_at: 10.minutes.from_now
    }.merge(attrs))
  end

  around do |example|
    Dir.mktmpdir("preview-log-reader") do |dir|
      @workspace_path = dir
      example.run
    end
  end

  attr_reader :workspace_path

  it "tails configured log paths and marks configured files that are missing" do
    FileUtils.mkdir_p(File.join(workspace_path, "log"))
    File.write(File.join(workspace_path, "log/development.log"), "line 1\nline 2\nline 3\n")
    configure_logs([ "log/development.log", "log/missing.log" ])

    logs = described_class.call(preview_environment(workspace_path), lines: 2)

    expect(logs.map(&:path)).to eq([ "log/development.log", "log/missing.log" ])
    expect(logs.first.content).to eq("line 2\nline 3")
    expect(logs.first.missing).to be(false)
    expect(logs.second.content).to eq("")
    expect(logs.second.missing).to be(true)
  end

  it "falls back to default Rails and Vite log paths when no preview config supplies logs" do
    FileUtils.mkdir_p(File.join(workspace_path, "log"))
    File.write(File.join(workspace_path, "log/vite.log"), "vite ready\n")
    configure_logs([])

    logs = described_class.call(preview_environment(workspace_path))

    expect(logs.map(&:path)).to eq([ "log/development.log", "log/vite.log" ])
    expect(logs.first).to have_attributes(content: "", missing: true)
    expect(logs.second).to have_attributes(content: "vite ready", missing: false)
  end

  it "ignores configured log paths that escape the preview workspace" do
    FileUtils.mkdir_p(File.join(workspace_path, "log"))
    File.write(File.join(workspace_path, "log/safe.log"), "inside\n")
    outside_path = "#{workspace_path}-outside.log"
    File.write(outside_path, "outside\n")
    configure_logs([ "log/safe.log", "../outside.log", outside_path ])

    logs = described_class.call(preview_environment(workspace_path))

    expect(logs.map(&:path)).to eq([ "log/safe.log" ])
    expect(logs.first.content).to eq("inside")
  ensure
    FileUtils.rm_f(outside_path) if outside_path
  end

  it "ignores a configured log symlink whose target escapes the preview workspace" do
    FileUtils.mkdir_p(File.join(workspace_path, "log"))
    outside_path = "#{workspace_path}-symlink-target.log"
    File.write(outside_path, "outside\n")
    FileUtils.ln_s(outside_path, File.join(workspace_path, "log/development.log"))
    configure_logs([ "log/development.log" ])

    expect(described_class.call(preview_environment(workspace_path))).to eq([])
  ensure
    FileUtils.rm_f(outside_path) if outside_path
  end

  it "clamps requested line counts to at least one line" do
    FileUtils.mkdir_p(File.join(workspace_path, "log"))
    File.write(File.join(workspace_path, "log/development.log"), "first\nlast\n")
    configure_logs([ "log/development.log" ])

    logs = described_class.call(preview_environment(workspace_path), lines: 0)

    expect(logs.first.content).to eq("last")
  end

  it "returns no logs when the preview workspace no longer exists" do
    missing_workspace = File.join(workspace_path, "missing")
    env = preview_environment(missing_workspace)

    expect(described_class.call(env)).to eq([])
  end

  describe "since cursor" do
    before do
      FileUtils.mkdir_p(File.join(workspace_path, "log"))
      configure_logs([ "log/development.log" ])
    end

    def read(since: nil) = described_class.call((@env ||= preview_environment(workspace_path)), lines: 50, since: since).first

    it "reports the file size and returns only appended bytes, so concatenation rebuilds the tail" do
      path = File.join(workspace_path, "log/development.log")
      File.write(path, "a\nb\n")
      first = read
      expect(first).to have_attributes(content: "a\nb", size: 4, incremental: false)

      File.write(path, "c\nd\n", mode: "a")
      second = read(since: { "log/development.log" => first.size })
      expect(second).to have_attributes(content: "\nc\nd", size: 8, incremental: true)
      expect(first.content + second.content).to eq("a\nb\nc\nd")

      unchanged = read(since: { "log/development.log" => second.size })
      expect(unchanged).to have_attributes(content: "", incremental: true)
    end

    it "falls back to a full tail when the file shrank (rotated)" do
      path = File.join(workspace_path, "log/development.log")
      File.write(path, "x\n")

      log = read(since: { "log/development.log" => 500 })

      expect(log).to have_attributes(content: "x", incremental: false, size: 2)
    end
  end
end
