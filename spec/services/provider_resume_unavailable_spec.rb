require "rails_helper"

RSpec.describe ProviderResumeUnavailable do
  def failed?(**overrides)
    described_class.failed_before_session?(
      **{ resume_requested: true, resume_available: false, is_error: true, outcome: "error", session_id: nil }.merge(overrides)
    )
  end

  it "names an unavailable resume from a requested resume that errored before any session" do
    expect(failed?).to be(true)
    expect(failed?(outcome: nil)).to be(true)
  end

  it "keeps a generic failure of a resume whose session is available" do
    expect(failed?(resume_available: true)).to be(false)
  end

  it "needs a resume request, an error and no reported session" do
    expect(failed?(resume_requested: false)).to be(false)
    expect(failed?(is_error: false)).to be(false)
    expect(failed?(session_id: "thread-1")).to be(false)
  end

  it "never overrides a specific provider outcome" do
    expect(failed?(outcome: ProviderAuthFailure::OUTCOME)).to be(false)
    expect(failed?(outcome: ProviderUsageLimit::OUTCOME)).to be(false)
  end
end
