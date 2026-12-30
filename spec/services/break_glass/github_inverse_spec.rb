require "rails_helper"

RSpec.describe BreakGlass::GithubInverse do
  let(:repository) { Factories.repository }
  let(:client) { instance_double(Octokit::Client) }
  subject(:replay) { described_class.new(repository) }

  before do
    allow(replay).to receive(:client).and_return(client)
  end

  it "restores recorded REST fields only within the original repository" do
    path = "/repos/#{repository.slug}/issues/12"
    expect(client).to receive(:patch).with(path, { title: "Before" })
    replay.call("method" => "PATCH", "path" => path, "body" => { "title" => "Before" })
    expect { replay.call("method" => "DELETE", "path" => "/repos/other/repo/issues/comments/12") }
      .to raise_error(ArgumentError)
  end

  it "leases each ref at the accepted tip and reports a racing push without forcing over it" do
    old = "1" * 40
    tip = "2" * 40
    zero = "0" * 40
    allow(client).to receive(:repository).with(repository.slug).and_return(double(node_id: "repo"))
    calls = []
    expect(client).to receive(:post).with("/graphql", anything).exactly(3).times do |_, body|
      input = JSON.parse(body).dig("variables", "input")
      calls << input.fetch("refUpdates").sole
      # The provider compares the tip inside the mutation. A racing push
      # wins the first comparison, while the other inverses still run.
      if calls.one?
        { errors: [ { type: "UNPROCESSABLE" } ] }
      else
        { data: { updateRefs: { clientMutationId: input.fetch("clientMutationId") } } }
      end
    end
    updates = { "refs/heads/topic" => { "sha" => old, "expected" => tip },
      "refs/heads/created" => { "sha" => zero, "expected" => tip },
      "refs/heads/deleted" => { "sha" => old, "expected" => zero } }
    expect { replay.call("restore_refs" => updates) }.to raise_error(described_class::RefChanged)
    expect(calls).to eq(updates.map do |name, change|
      { "name" => name, "beforeOid" => change["expected"], "afterOid" => change["sha"], "force" => true }
    end)
  end

  it "refuses a legacy unconditional ref patch" do
    expect { replay.call("method" => "PATCH", "path" => "/repos/#{repository.slug}/git/refs/heads/main") }
      .to raise_error(described_class::RefChanged)
  end
end
