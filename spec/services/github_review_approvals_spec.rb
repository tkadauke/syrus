require "rails_helper"
require "ostruct"

RSpec.describe GithubReviewApprovals do
  def review(state:, login: "reviewer", type: "User", association: "MEMBER", commit_id: "head", submitted_at: nil)
    OpenStruct.new(
      state: state, commit_id: commit_id, author_association: association, submitted_at: submitted_at,
      user: OpenStruct.new(login: login, type: type)
    )
  end

  it "takes each reviewer's latest decisive review, ignoring comments" do
    reviews = [ review(state: "CHANGES_REQUESTED"), review(state: "APPROVED"), review(state: "COMMENTED") ]

    expect(described_class.standing_approvals(reviews)).to contain_exactly(reviews[1])
    expect(described_class.changes_requested?(reviews)).to be(false)
  end

  it "orders by submitted_at when GitHub gives it" do
    reviews = [
      review(state: "APPROVED", submitted_at: 1.hour.ago.iso8601),
      review(state: "CHANGES_REQUESTED", submitted_at: 2.hours.ago.iso8601)
    ]

    expect(described_class.standing_approvals(reviews)).to contain_exactly(reviews[0])
  end

  it "has no standing approval while any reviewer requests changes" do
    reviews = [ review(state: "APPROVED"), review(state: "CHANGES_REQUESTED", login: "other", type: "Bot") ]

    expect(described_class.changes_requested?(reviews)).to be(true)
    expect(described_class.standing_approvals(reviews)).to be_empty
  end

  it "drops a dismissed approval" do
    expect(described_class.standing_approvals([ review(state: "APPROVED"), review(state: "DISMISSED") ])).to be_empty
  end

  it "never counts a bot's approval" do
    expect(described_class.standing_approvals([ review(state: "APPROVED", login: "helper[bot]") ])).to be_empty
    expect(described_class.standing_approvals([ review(state: "APPROVED", login: "helper", type: "Bot") ])).to be_empty
  end

  it "filters by write access and commit only when asked" do
    outside = review(state: "APPROVED", association: "CONTRIBUTOR", commit_id: "old")

    expect(described_class.standing_approvals([ outside ])).to be_empty
    expect(described_class.standing_approvals([ outside ], write_access: false)).to eq([ outside ])
    expect(described_class.standing_approvals([ outside ], write_access: false, commit_sha: "head")).to be_empty
  end

  it "reads hash-shaped reviews" do
    hash_review = { "state" => "APPROVED", "author_association" => "OWNER", "user" => { "login" => "owner" } }

    expect(described_class.standing_approvals([ hash_review ])).to eq([ hash_review ])
  end
end
