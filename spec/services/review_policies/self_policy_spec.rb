require "rails_helper"

RSpec.describe ReviewPolicies::SelfPolicy do
  let(:owner) { Factories.user }
  let(:other) { Factories.user }
  let(:repo) { Factories.repository(user: owner, review_policy: "self") }

  def job_with_approvals(*approvers)
    job = Factories.job_record(user: owner, owner_user: owner, repository: repo, state: "implemented")
    approvers.each { |u| JobApproval.create!(job: job, user: u) }
    job
  end

  subject(:policy) { described_class.new(job_with_approvals(*approvers)) }

  describe "#multi_person?" do
    let(:approvers) { [] }
    it { is_expected.not_to be_multi_person }
  end

  describe "#eligible_approver?" do
    let(:approvers) { [] }

    it "allows only the effective owner" do
      expect(policy.eligible_approver?(owner)).to be(true)
      expect(policy.eligible_approver?(other)).to be(false)
    end
  end

  context "with no approvals" do
    let(:approvers) { [] }
    it { is_expected.not_to be_satisfied }
    it { expect(policy.pending_description).to eq("Waiting for owner to approve") }
  end

  context "with owner approval" do
    let(:approvers) { [owner] }
    it { is_expected.to be_satisfied }
    it { expect(policy.pending_description).to be_nil }
  end

  context "with only a non-owner approval" do
    let(:approvers) { [other] }
    it { is_expected.not_to be_satisfied }
    it { expect(policy.pending_description).to eq("Waiting for owner to approve") }
  end

  context "when owner_user_id is nil (falls back to user_id)" do
    def job_with_approvals(*approvers)
      job = Factories.job_record(user: owner, owner_user_id: nil, repository: repo, state: "implemented")
      approvers.each { |u| JobApproval.create!(job: job, user: u) }
      job
    end

    context "with no approvals" do
      let(:approvers) { [] }
      it { is_expected.not_to be_satisfied }
    end

    context "with the creator's approval" do
      let(:approvers) { [owner] }
      it { is_expected.to be_satisfied }
    end

    context "with only a non-creator approval" do
      let(:approvers) { [other] }
      it { is_expected.not_to be_satisfied }
    end
  end
end
