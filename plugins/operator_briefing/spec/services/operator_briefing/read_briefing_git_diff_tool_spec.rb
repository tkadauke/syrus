require "rails_helper"

RSpec.describe OperatorBriefing::Tools::ReadBriefingGitDiffTool do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_with_run(user: user, repository: repository) }
  let(:workflow) { job.latest_workflow }
  let(:step) { workflow.steps.first }
  let(:run) { step.runs.first }
  let(:window_start) { 2.days.ago.change(usec: 0) }
  let(:window_end) { 1.hour.ago.change(usec: 0) }
  let!(:briefing) do
    OperatorBriefing::Briefing.create!(
      job: job,
      repository: repository,
      owner_user: user,
      window_start: window_start,
      window_end: window_end
    )
  end
  let(:workspace_path) { StepWorkspace.for(step, run: run).path }

  around do |example|
    Dir.mktmpdir do |dir|
      previous = ENV["SYRUS_DATA_ROOT"]
      ENV["SYRUS_DATA_ROOT"] = dir
      example.run
    ensure
      ENV["SYRUS_DATA_ROOT"] = previous
    end
  end

  before do
    PluginRecord.find_or_create_by!(name: "operator_briefing").update!(enabled: true, disableable: true)
    Feature.clear_enabled_cache!("operator_briefing")
    FileUtils.mkdir_p(workspace_path)
  end

  def git(*args, env: {})
    GitRunner.new.run(*args, chdir: workspace_path.to_s, env: env)
  end

  def commit(path, text, at:)
    file = workspace_path.join(path)
    FileUtils.mkdir_p(file.dirname)
    file.write(text)
    git("add", path)
    git("-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-m", text.first(12),
        env: { "GIT_AUTHOR_DATE" => at.iso8601, "GIT_COMMITTER_DATE" => at.iso8601 })
  end

  def payload(response)
    JSON.parse(response.content.first[:text], symbolize_names: true)
  end

  it "reads patch output for the briefing window and optional path" do
    git("init")
    commit("app/models/user.rb", "old version", at: window_start - 1.hour)
    commit("other.rb", "unrelated", at: window_start + 1.hour)
    commit("app/models/user.rb", "changed CODEX_API_KEY=sk-secret-value-abcdefghijklmnop", at: window_start + 2.hours)
    commit("app/models/user.rb", "future version", at: window_end + 1.minute)

    response = described_class.call(
      server_context: { run: run },
      path: "app/models/user.rb",
      max_bytes: 4_000
    )

    expect(response).not_to be_error, response.content.first[:text]
    patch = payload(response).fetch(:patch)
    expect(patch).to include("+changed", "-old version", "1 file changed")
    expect(patch).not_to include("+old version", "other.rb", "future version")
    expect(payload(response)).to include(
      repository: { id: repository.id, slug: repository.slug },
      window_start: window_start.iso8601,
      window_end: window_end.iso8601,
      path: "app/models/user.rb",
      truncated: false
    )
    expect(payload(response)[:patch]).to include("[REDACTED]")
    expect(payload(response)[:patch]).not_to include("sk-secret-value-abcdefghijklmnop")
  end

  it "reports renames even when the repository disables rename detection" do
    git("init")
    git("config", "--local", "diff.renames", "false")
    commit("old.rb", "unchanged", at: window_start - 1.hour)
    git("mv", "old.rb", "new.rb")
    commit("new.rb", "unchanged", at: window_start + 1.hour)

    response = described_class.call(server_context: { run: run })

    expect(response).not_to be_error, response.content.first[:text]
    expect(payload(response).fetch(:patch)).to include("rename from old.rb", "rename to new.rb")
  end

  it "caps payloads at the requested bounded byte limit" do
    git("init")
    commit("large.rb", "x" * 1_500, at: window_start + 1.hour)

    response = described_class.call(server_context: { run: run }, max_bytes: 1_000)

    expect(response).not_to be_error, response.content.first[:text]
    result = payload(response)
    expect(result[:truncated]).to be(true)
    expect(result[:patch].bytesize).to eq(1_000)
  end

  it "identifies the unavailable Git diff and includes Git's diagnostic" do
    response = described_class.call(server_context: { run: run })

    expect(response).to be_error
    expect(response.content.first[:text]).to include("git diff unavailable")
    expect { git("log") }.to raise_error(GitRunner::GitError) do |error|
      expect(error.output).to be_present
      expect(response.content.first[:text]).to include(error.output.strip)
    end
  end
end
