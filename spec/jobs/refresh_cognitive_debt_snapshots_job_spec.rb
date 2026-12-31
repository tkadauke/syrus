require "rails_helper"

RSpec.describe RefreshCognitiveDebtSnapshotsJob do
  let_it_be(:user) { Factories.user }

  before { allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new) }

  def snapshot(repository)
    Rails.cache.read(App::CognitiveDebtPayload.cache_key(repository))
  end

  it "warms the snapshot for each polled repository" do
    polled = Factories.repository(user: user, owner: "acme", name: "polled")
    polled.update!(polling_enabled: true)

    described_class.perform_now

    expect(snapshot(polled)).to be_present
  end

  it "skips repositories that are not polled" do
    quiet = Factories.repository(user: user, owner: "acme", name: "quiet")
    quiet.update!(polling_enabled: false)

    described_class.perform_now

    expect(snapshot(quiet)).to be_nil
  end

  # One repository's rollup must not stop the rest being warmed: a stale entry
  # just falls back to computing inline on the next request.
  it "continues after a repository raises" do
    first = Factories.repository(user: user, owner: "acme", name: "first")
    second = Factories.repository(user: user, owner: "acme", name: "second")
    [ first, second ].each { |r| r.update!(polling_enabled: true) }

    allow(App::CognitiveDebtPayload).to receive(:refresh!).and_call_original
    allow(App::CognitiveDebtPayload).to receive(:refresh!).with(repository: first).and_raise(StandardError, "boom")

    expect { described_class.perform_now }.not_to raise_error
    expect(snapshot(first)).to be_nil
    expect(snapshot(second)).to be_present
  end
end
