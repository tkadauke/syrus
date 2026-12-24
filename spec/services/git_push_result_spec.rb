require "rails_helper"

RSpec.describe GitPushResult do
  def error(output, command: [ "push", "--porcelain", "origin" ], kind: nil) = GitRunner::GitError.new(command, 1, output, kind:)
  def ref_line(flag, summary) = "#{flag}\trefs/heads/x:refs/heads/x\t#{summary}"

  it "parses porcelain ref statuses and ignores progress output" do
    refs = described_class.parse("Writing objects: 100% (523/523)\n#{ref_line('!', '[rejected] (fetch first)')}\nDone")
    expect(refs.map(&:to_h)).to eq([ { flag: "!", ref: "refs/heads/x:refs/heads/x", summary: "[rejected]", reason: "fetch first" } ])
  end

  it "recognises non-fast-forward rejections from the porcelain status" do
    [ "non-fast-forward", "fetch first" ].each do |reason|
      expect(described_class.classify(error(ref_line("!", "[rejected] (#{reason})"))).kind).to eq(:non_fast_forward)
    end
  end

  it "does not treat 'failed to push some refs' text as non-fast-forward" do
    output = "error: failed to push some refs to 'x'\n#{ref_line('!', '[remote rejected] (protected branch)')}"
    expect(described_class.classify(error(output)).kind).to eq(:rejected)
    expect(described_class.non_fast_forward?(error("error: failed to push some refs; hint: non-fast-forward"))).to be(false)
  end

  it "classifies other rejections as rejected and server-side failures as transport" do
    expect(described_class.classify(error(ref_line("!", "[rejected] (already exists)"))).kind).to eq(:rejected)
    expect(described_class.classify(error(ref_line("!", "[remote failure] (unpack failed)"))).kind).to eq(:transport)
    expect(described_class.classify(error("fatal: unable to access 'https://x/': connection reset", kind: :transport_transient)).kind).to eq(:transport)
  end

  it "keeps ref-less authentication and permission failures permanent, even with progress numbers" do
    [ "fatal: Authentication failed for 'https://x/'", "remote: Permission denied\nfatal: Could not read from remote repository",
      "Writing objects: 100% (523/523)\nfatal: Authentication failed" ].each do |output|
      outcome = described_class.classify(error(output))
      expect(outcome.kind).to eq(:failed)
      expect(outcome).to be_permanent
    end
  end

  it "reports commands other than push as :not_a_push" do
    expect(described_class.classify(error("anything", command: [ "merge" ])).kind).to eq(:not_a_push)
  end
end
