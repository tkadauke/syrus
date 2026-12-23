require "rails_helper"
RSpec.describe Coworkers::PushFailure do
  def failure(output, command: [ "push", "--porcelain" ], kind: nil) = GitRunner::GitError.new(command, 1, output, kind:)
  def ref_line(flag, summary) = "#{flag}\trefs/heads/x:refs/heads/x\t#{summary}"

  it "classifies a push that evaluated no ref (transport) as transient" do
    expect(described_class.for(failure("fatal: unable to access 'https://example.test/': connection reset", kind: :transport_transient))).to be_transient
    expect(described_class.for(failure(ref_line("!", "[remote failure] (internal error)")))).to be_transient
  end
  it "keeps authentication failures permanent even when progress output has 5xx-looking numbers" do
    output = "Writing objects: 100% (523/523), done.\nfatal: Authentication failed for 'https://example.test/'"
    expect(described_class.for(failure(output))).not_to be_transient
  end
  it "keeps remote-declined and rejected refs permanent, whatever the message says" do
    [ ref_line("!", "[remote rejected] (protected branch hook declined)"),
      ref_line("!", "[remote rejected] (HTTP 503 Internal Server Error)"),
      ref_line("!", "[rejected] (non-fast-forward)"),
      "Writing objects: 100% (523/523), done.\nremote: failed to push some refs\n#{ref_line('!', '[remote rejected] (GH006)')}" ].each do |output|
      expect(described_class.for(failure(output))).not_to be_transient, output
    end
  end
  it "does not treat progress numbers as a server error when a ref status is present" do
    output = "Writing objects: 100% (523/523)\n#{ref_line('!', '[remote rejected] (denied)')}"
    expect(described_class.for(failure(output)).kind).to eq("permanent")
  end
  it "treats failures of non-push commands as permanent" do
    expect(described_class.for(failure("connection reset", command: [ "rebase" ]))).not_to be_transient
  end
end
