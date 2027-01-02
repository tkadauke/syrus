require "rails_helper"

RSpec.describe JobPolicy do
  # The first User created in the process is auto-promoted to admin
  # (User#promote_first_user_to_admin) — create the admin first so the
  # other lets are guaranteed non-admin regardless of reference order.
  let(:admin) { Factories.user(admin: true) }
  let(:owner) { admin && Factories.user }
  let(:other_user) { admin && Factories.user }
  let(:member) { admin && Factories.user }
  let(:writer) { admin && Factories.user }
  let(:job) { Factories.job_record(user: owner) }

  before do
    RepositoryMembership.create!(repository: job.repository, user: member, role: "read")
    RepositoryMembership.create!(repository: job.repository, user: writer, role: "write")
  end

  describe "#show?" do
    it "allows the owning user" do
      expect(described_class.new(owner, job)).to be_show
    end

    it "allows a user with repository membership who does not own the job" do
      expect(described_class.new(member, job)).to be_show
    end

    it "denies a user with no membership on the job's repository" do
      expect(described_class.new(other_user, job)).not_to be_show
    end

    it "allows a global admin regardless of ownership" do
      expect(described_class.new(admin, job)).to be_show
    end

    it "does not let ownership bypass an origin visibility restriction" do
      job.update!(origin: "private_tasks", origin_id: "7")

      with_job_visibility_restriction(origin: "private_tasks", visible_origin_ids: []) do
        expect(described_class.reviewable_by(owner)).not_to include(job)
        expect(described_class.new(owner, job)).not_to be_show
        expect(described_class.new(admin, job)).to be_show
      end
    end
  end

  describe "#write?" do
    it "allows the owning user" do
      expect(described_class.new(owner, job)).to be_write
    end

    it "denies a read-tier repository member who does not own the job" do
      expect(described_class.new(member, job)).not_to be_write
    end

    it "denies a write-tier repository member who does not own the job" do
      expect(described_class.new(writer, job)).not_to be_write
    end

    it "denies a user with no membership on the job's repository" do
      expect(described_class.new(other_user, job)).not_to be_write
    end

    it "allows a global admin regardless of ownership" do
      expect(described_class.new(admin, job)).to be_write
    end
  end

  describe "capability groups" do
    it "lets the effective owner manage execution" do
      job.update!(owner_user: member)

      expect(described_class.new(member, job)).to be_manage_execution
      expect(described_class.new(owner, job)).not_to be_manage_execution
    end

    it "keeps review and claiming available to repository writers" do
      policy = described_class.new(writer, job)

      expect(policy).to be_review
      expect(policy).to be_claim
      expect(policy).not_to be_manage_execution
    end

    it "allows a read-tier two-person reviewer to review without allowing a claim" do
      job.repository.update!(review_policy: "two_person")

      policy = described_class.new(member, job)

      expect(policy).to be_review
      expect(described_class.reviewable_by(member)).to include(job)
      expect(policy).not_to be_claim
      expect(policy).not_to be_manage_execution
    end

    it "allows a read-tier final-say reviewer to review without allowing a claim" do
      job.repository.update!(review_policy: "final_say")
      RepositoryFinalApprover.create!(repository: job.repository, user: member)

      policy = described_class.new(member, job)

      expect(policy).to be_review
      expect(described_class.reviewable_by(member)).to include(job)
      expect(policy).not_to be_claim
      expect(policy).not_to be_manage_execution
    end

    it "does not treat an unrelated read-tier member as a reviewer" do
      expect(described_class.reviewable_by(member)).not_to include(job)
      expect(described_class.new(member, job)).not_to be_review
    end

    it "lets only the claimant release a claim without administration" do
      job.update!(claimed_by_user: writer, claimed_at: Time.current)

      expect(described_class.new(writer, job)).to be_unclaim
      expect(described_class.new(owner, job)).not_to be_unclaim
    end

    it "reserves administration for admins" do
      expect(described_class.new(admin, job)).to be_administer
      expect(described_class.new(owner, job)).not_to be_administer
    end
  end

  describe "team-inherited access" do
    let(:team_member) { admin && Factories.user }
    let(:team) { Team.create!(name: "Platform") }

    before { team.team_memberships.create!(user: team_member, role: "member") }

    it "allows #show? through any team grant, mirroring a direct membership" do
      team.team_repositories.create!(repository: job.repository, role: "read")

      expect(described_class.new(team_member, job)).to be_show
    end

    it "allows review and claiming, but not execution management, through a write-tier team grant" do
      team.team_repositories.create!(repository: job.repository, role: "write")

      policy = described_class.new(team_member, job)
      expect(policy).to be_review
      expect(policy).to be_claim
      expect(policy).not_to be_write
    end

    it "denies #write? through a read-tier team grant" do
      team.team_repositories.create!(repository: job.repository, role: "read")

      expect(described_class.new(team_member, job)).not_to be_write
    end
  end

  describe "Scope#resolve" do
    it "returns jobs on repositories the user is a member of, matching Job.accessible_to (mirrors Epic)" do
      owned = job
      Factories.job_record(user: other_user)

      resolved = described_class::Scope.new(owner, Job).resolve

      expect(resolved).to contain_exactly(owned)
    end

    it "includes jobs owned by other members of a shared repository" do
      owned = job

      resolved = described_class::Scope.new(member, Job).resolve

      expect(resolved).to contain_exactly(owned)
    end

    it "excludes jobs on repositories the user has no membership on" do
      job
      foreign = Factories.job_record(user: other_user)

      resolved = described_class::Scope.new(owner, Job).resolve

      expect(resolved).not_to include(foreign)
    end

    it "does not bypass for a global admin (only the per-record predicates do)" do
      job
      foreign = Factories.job_record(user: other_user)

      resolved = described_class::Scope.new(admin, Job).resolve

      expect(resolved).not_to include(foreign)
    end
  end
end
