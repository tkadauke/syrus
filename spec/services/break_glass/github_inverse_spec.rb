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

  it "restores an accepted push and refuses to overwrite a later push" do
    old = "1" * 40
    tip = "2" * 40
    inverse = { "restore_refs" => { "refs/heads/topic" => { "sha" => old, "expected" => tip } } }
    allow(client).to receive(:ref).with(repository.slug, "heads/topic")
      .and_return(double(object: double(sha: tip)), double(object: double(sha: "3" * 40)))
    expect(client).to receive(:update_ref).with(repository.slug, "heads/topic", old, true).once
    replay.call(inverse)
    inverse.fetch("restore_refs")["refs/heads/created"] = { "sha" => "0" * 40, "expected" => tip }
    allow(client).to receive(:ref).with(repository.slug, "heads/created").and_return(double(object: double(sha: tip)))
    expect(client).to receive(:delete_ref).with(repository.slug, "heads/created")
    expect { replay.call(inverse) }.to raise_error(described_class::RefChanged)
  end
end
