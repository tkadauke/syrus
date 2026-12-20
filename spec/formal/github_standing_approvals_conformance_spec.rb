require "rails_helper"

# Conformance (formal/ORACLE.md): the fixture exhausts ordered schedules of up
# to two reviews for two reviewers. Each case runs the real service with head
# filtering enabled and compares the reviewers whose approvals stand.
RSpec.describe "GithubStandingApprovals model conformance" do
  cases = FormalConformance.cases("github_standing_approvals")

  def ruby_review(review, index)
    {
      state: review.fetch("state").gsub(/([a-z])([A-Z])/, "\\1_\\2").upcase,
      submitted_at: Time.zone.at(index),
      commit_id: review.fetch("currentHead") ? "current" : "stale",
      author_association: "NONE",
      user: {
        login: "reviewer-#{review.fetch("reviewer")}",
        type: review.fetch("human") ? "User" : "Bot"
      }
    }
  end

  it "covers every schedule of zero through two reviews for two reviewers" do
    expect(cases.size).to eq(211)
    expect(cases.map { |example| example.fetch("reviews").size }.uniq).to eq([ 0, 1, 2 ])
  end

  cases.each_with_index do |example, case_index|
    it "matches the real approval decision for fixture case #{case_index}" do
      reviews = example.fetch("reviews").each_with_index.map { |review, index| ruby_review(review, index) }
      standing = GithubReviewApprovals.standing_approvals(
        reviews, write_access: false, commit_sha: "current"
      )

      expect(standing.map { |review| review.dig(:user, :login).delete_prefix("reviewer-").to_i })
        .to eq(example.fetch("standing_reviewers"))
    end
  end
end
