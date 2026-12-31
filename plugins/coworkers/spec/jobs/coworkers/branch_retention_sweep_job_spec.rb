require "rails_helper"

RSpec.describe Coworkers::BranchRetentionSweepJob do
  it "sweeps later coworkers before retrying an isolated failure" do
    owner = Factories.user
    repository = Factories.repository(user: owner)
    first = Coworkers::Coworker.create!(owner_user: owner, name: "First", handle: "first-sweep",
      workspace_repo: repository.remote_url)
    second = Coworkers::Coworker.create!(owner_user: owner, name: "Second", handle: "second-sweep",
      workspace_repo: repository.remote_url)
    failure = GitRunner::GitError.new([ "fetch" ], 1, "temporarily unavailable")
    branch = "coworkers/run/#{second.id}-1234"
    refs = [ { branch:, sha: "a" * 40, committed_at: 1.month.ago } ]
    allow(Coworkers::RemoteWorkspace).to receive(:for_coworker).and_call_original
    allow(Coworkers::RemoteWorkspace).to receive(:for_coworker).with(first).and_raise(failure)
    remote = Coworkers::RemoteWorkspace.for_coworker(second)
    allow(Coworkers::RemoteWorkspace).to receive(:for_coworker).with(second).and_return(remote)
    allow(remote).to receive(:merged_run_refs).and_return(refs.dup)
    allow(remote).to receive(:delete_if_matches!) do |name, expected_sha:|
      refs.delete_if { |ref| ref[:branch] == name && ref[:sha] == expected_sha }
    end

    expect { described_class.new.perform }.to raise_error(failure)
    expect(refs).to be_empty
  end
end
