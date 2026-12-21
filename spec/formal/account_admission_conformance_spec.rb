require "rails_helper"

# Fixture conformance for formal/SyrusModel/AccountAdmission.lean. Each case
# calls the real admission service and compares its persisted effects with the
# oracle's answer. The Lean theorem separately checks every modeled schedule.
RSpec.describe "AccountAdmission model conformance" do
  FormalConformance.cases("account_admission").each do |example|
    it "matches #{example.slice('path', 'invitation_accepted', 'invitation_expired', 'users_exist', 'linked_subject', 'email_verified', 'matching_user')}" do
      AppSetting.current.update!(signups_open: false)
      invitation = nil
      outcome, user = case example.fetch("path")
      when "invitation"
        inviter = Factories.user(email_address: "inviter-#{SecureRandom.hex(4)}@example.com")
        invitation = Invitation.create!(
          invited_by: inviter,
          email_address: "guest-#{SecureRandom.hex(4)}@example.com",
          expires_at: example.fetch("invitation_expired") ? 1.minute.ago : 1.day.from_now
        )
        invitation.accept! if example.fetch("invitation_accepted")
        before_users = User.count
        before_identities = SignInIdentity.count
        result = Signups::Creator.call(
          attributes: { email_address: invitation.email_address, password: "supersecret" }, invitation:
        )
        [result.status.to_s, result.user]
      when "bootstrap"
        Factories.user(email_address: "existing-#{SecureRandom.hex(4)}@example.com") if example.fetch("users_exist")
        before_users = User.count
        before_identities = SignInIdentity.count
        result = Signups::Creator.call(
          attributes: { email_address: "bootstrap-#{SecureRandom.hex(4)}@example.com", password: "supersecret" }
        )
        [result.status.to_s, result.user]
      when "oidc"
        local_user = if example.fetch("linked_subject") || example.fetch("matching_user")
          Factories.user(email_address: "oidc-#{SecureRandom.hex(4)}@example.com")
        end
        subject = "subject-#{SecureRandom.hex(4)}"
        if example.fetch("linked_subject")
          local_user.sign_in_identities.create!(provider: "example", subject:, email: local_user.email_address, groups: [])
        end
        before_users = User.count
        before_identities = SignInIdentity.count
        email = example.fetch("matching_user") ? local_user.email_address : "unknown-#{SecureRandom.hex(4)}@example.com"
        identity = Syrus::Plugin::SignInProvider::Identity.new(
          provider: "example", subject:, email:, email_verified: example.fetch("email_verified"), name: "Ada", groups: []
        )
        result = SignInIdentityResolver.resolve(identity)
        [(result.error || :linked).to_s, result.user]
      end

      expect(outcome).to eq(example.fetch("outcome"))
      expect(User.count - before_users).to eq(example.fetch("creates_user") ? 1 : 0)
      expect(SignInIdentity.count - before_identities).to eq(example.fetch("creates_identity") ? 1 : 0)
      expect(invitation&.reload&.accepted? || false).to eq(example.fetch("invitation_accepted_after"))
      expect(user&.admin? || false).to eq(example.fetch("admin")) if example.fetch("path") == "bootstrap"
    end
  end
end
