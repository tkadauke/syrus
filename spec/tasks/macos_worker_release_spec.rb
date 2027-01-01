require "rails_helper"
require "rake"
require "tmpdir"

RSpec.describe "macos_worker_release rake tasks" do
  let(:sha) { "0123456789" }

  before(:all) do
    Rails.application.load_tasks
  end

  before do
    %w[migrated current publish].each { |name| Rake::Task["macos_worker_release:#{name}"].reenable }
  end

  around do |example|
    with_env(GIT_SHA: sha, SYRUS_APP_HOST: "syrus.example.test") { example.run }
  end

  # Sets (nil: unsets) ENV entries for the block, then restores them.
  def with_env(values)
    saved = values.keys.to_h { |key| [ key.to_s, ENV[key.to_s] ] }
    values.each { |key, value| value.nil? ? ENV.delete(key.to_s) : ENV[key.to_s] = value }
    yield
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def exit_status(task)
    Rake::Task["macos_worker_release:#{task}"].invoke
    nil
  rescue SystemExit => e
    e.status
  end

  def artifact(dir)
    path = File.join(dir, "syrus-worker-macos-arm64-#{sha}.tar.gz")
    File.binwrite(path, "artifact bytes")
    File.write("#{path}.sig", "c2lnbmF0dXJl\n")
    path
  end

  it "reports the primary database as migrated when no migration is pending" do
    expect(exit_status("migrated")).to eq(0)
  end

  it "publishes the artifact for GIT_SHA and makes it the active release" do
    Dir.mktmpdir do |dir|
      path = artifact(dir)
      with_env(ARTIFACT: path, FULL_GIT_SHA: "#{sha}#{"a" * 30}", SYRUS_RELEASE_VERSION: "v0.0.0-deploy.#{sha}") do
        expect { Rake::Task["macos_worker_release:publish"].invoke }.to output(/#{sha} is active/).to_stdout
      end
    end

    desired = AppSetting.macos_worker_desired_release
    expect(desired).to include(
      "git_sha" => sha,
      "artifact_signature" => "c2lnbmF0dXJl",
      "artifact_url" => "https://syrus.example.test/api/v1/app/admin/macos_worker_update/artifact"
    )
    expect(MacosWorkerRelease.blob_for(sha).download).to eq("artifact bytes")
  end

  it "reports the revision as current only once it is stored and active" do
    expect(exit_status("current")).to eq(1)

    Dir.mktmpdir do |dir|
      path = artifact(dir)
      with_env(ARTIFACT: path) do
        expect { Rake::Task["macos_worker_release:publish"].invoke }.to output.to_stdout
      end
    end

    Rake::Task["macos_worker_release:current"].reenable
    expect(exit_status("current")).to eq(0)
  end

  it "refuses to publish without the public host Mac workers reach Syrus at" do
    Dir.mktmpdir do |dir|
      with_env(ARTIFACT: artifact(dir), SYRUS_APP_HOST: nil) do
        expect { Rake::Task["macos_worker_release:publish"].invoke }
          .to raise_error(SystemExit).and output(/SYRUS_APP_HOST/).to_stderr
      end
    end
    expect(MacosWorkerRelease.desired_git_sha).to be_nil
  end
end
