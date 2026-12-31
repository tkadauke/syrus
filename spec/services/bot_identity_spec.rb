require "rails_helper"

RSpec.describe BotIdentity do
  describe ".github_handle" do
    it "uses the explicit GitHub handle when present" do
      user = Factories.user(github_handle: "octavia", email_address: "o@example.com")

      expect(described_class.github_handle(user)).to eq("octavia")
    end

    it "falls back to a sanitized email local-part" do
      user = Factories.user(github_handle: nil, email_address: "Tiberius+Ops@example.com")

      expect(described_class.github_handle(user)).to eq("tiberius-ops")
    end
  end

  describe ".human_name" do
    it "prefers name, then GitHub handle, then email local-part" do
      named = Factories.user(name: "Tiberius Claudius", github_handle: "claudius")
      handled = Factories.user(name: nil, github_handle: "octavia", email_address: "octavia@example.com")
      emailed = Factories.user(name: nil, github_handle: nil, email_address: "brutus@example.com")

      expect(described_class.human_name(named)).to eq("Tiberius Claudius")
      expect(described_class.human_name(handled)).to eq("octavia")
      expect(described_class.human_name(emailed)).to eq("brutus")
    end
  end

  describe ".prefix_comment" do
    it "prefixes comments with the represented GitHub handle" do
      user = Factories.user(github_handle: "lucius")

      expect(described_class.prefix_comment("Ship it.", on_behalf_of: user))
        .to eq("<!-- syrus-relayed-comment -->\nSyrus on behalf of @lucius\n\nShip it.")
    end

    it "returns the original body when no handle can be derived" do
      user = Factories.user(github_handle: nil, email_address: "---@example.com")

      expect(described_class.prefix_comment("Ship it.", on_behalf_of: user)).to eq("Ship it.")
      expect(described_class.prefix_comment("Ship it.")).to eq("Ship it.")
    end
  end

  describe "GitHub comment authorship" do
    it "matches the operator login for a PAT-authored Job" do
      user = Factories.user(github_handle: "Octavia")
      job = Factories.job_record(user: user, credential_mode: "pat")
      comment = double(user: double(login: "octavia"))

      expect(described_class.for(job).authored_github_comment?(comment)).to be true
    end

    it "matches the configured App bot login for an App-authored Job" do
      AppSetting.current.update!(github_app_slug: "syrus-local")
      job = Factories.job_record
      job.update!(credential_mode: "app")
      comment = double(user: double(login: "syrus-local[bot]"))

      expect(described_class.for(job).authored_github_comment?(comment)).to be true
    end

    it "rejects a foreign author even when the comment body carries a Syrus marker" do
      user = Factories.user(github_handle: "operator")
      job = Factories.job_record(user: user, credential_mode: "pat")
      comment = double(user: double(login: "reviewer"))

      expect(described_class.for(job).authored_github_comment?(comment)).to be false
    end
  end

  describe ".for_owner" do
    it "uses the owner's human identity when they have a connected GitHub PAT" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      user = Factories.user(name: "Human Operator", email_address: "human@example.com", github_token: "ghp_test")
      installation = Factories.installation(user: user, account_login: "acme")
      repository = Factories.repository(user: user, owner: "acme", installation: installation)

      identity = described_class.for_owner(user, repository: repository)

      expect(identity.git_name).to eq("Human Operator")
      expect(identity.git_email).to eq("human@example.com")
    end

    it "falls back to the GitHub App bot identity when the owner has no connected PAT and the app is active" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      user = Factories.user(name: "Human Operator", email_address: "human@example.com", github_token: nil)
      installation = Factories.installation(user: user, account_login: "acme")
      repository = Factories.repository(user: user, owner: "acme", installation: installation)

      identity = described_class.for_owner(user, repository: repository)

      expect(identity.git_name).to eq("tkadauke-syrus[bot]")
      expect(identity.git_email).to eq("tkadauke-syrus[bot]@users.noreply.github.com")
    end

    it "uses the human identity when the app is not registered or the installation is inactive" do
      AppSetting.current.update!(github_app_id: nil, github_app_slug: "tkadauke-syrus")
      user = Factories.user(name: "Human Operator", email_address: "human@example.com", github_token: nil)
      installation = Factories.installation(user: user, account_login: "acme", removed_at: Time.current)
      repository = Factories.repository(user: user, owner: "acme", installation: installation)

      identity = described_class.for_owner(user, repository: repository)

      expect(identity.git_name).to eq("Human Operator")
      expect(identity.git_email).to eq("human@example.com")
    end
  end

  describe "git author identity" do
    it "uses the GitHub App bot identity when the app is active and the owner has no connected PAT" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      user = Factories.user(name: "Human Operator", email_address: "human@example.com", github_token: nil)
      installation = Factories.installation(user: user, account_login: "acme")
      repository = Factories.repository(user: user, owner: "acme", installation: installation)
      job = Factories.job_record(repository: repository)

      identity = described_class.for(job)

      expect(identity.git_name).to eq("tkadauke-syrus[bot]")
      expect(identity.git_email).to eq("tkadauke-syrus[bot]@users.noreply.github.com")
    end

    it "falls back to the human identity when the app is not registered or the installation is inactive" do
      AppSetting.current.update!(github_app_id: nil, github_app_slug: "tkadauke-syrus")
      user = Factories.user(name: "Human Operator", email_address: "human@example.com")
      installation = Factories.installation(user: user, account_login: "acme", removed_at: Time.current)
      repository = Factories.repository(user: user, owner: "acme", installation: installation)
      job = Factories.job_record(repository: repository)

      identity = described_class.for(job)

      expect(identity.git_name).to eq("Human Operator")
      expect(identity.git_email).to eq("human@example.com")
    end

    it "prefers the owner's own connected GitHub PAT over the App identity for ordinary Jobs" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      user = Factories.user(name: "Human Operator", email_address: "human@example.com", github_token: "ghp_test")
      installation = Factories.installation(user: user, account_login: "acme")
      repository = Factories.repository(user: user, owner: "acme", installation: installation)
      job = Factories.job_record(repository: repository, kind: "direct", issue_number: nil)

      identity = described_class.for(job)

      expect(identity.git_name).to eq("Human Operator")
      expect(identity.git_email).to eq("human@example.com")
    end

    it "keeps the App bot identity for infrastructure-kind Jobs even when the owner has a connected PAT" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      user = Factories.user(name: "Human Operator", email_address: "human@example.com", github_token: "ghp_test")
      installation = Factories.installation(user: user, account_login: "acme")
      repository = Factories.repository(user: user, owner: "acme", installation: installation)
      job = repository.jobs.create!(
        user: user,
        kind: "main_grader",
        state: "queued"
      )

      identity = described_class.for(job)

      expect(identity.git_name).to eq("tkadauke-syrus[bot]")
      expect(identity.git_email).to eq("tkadauke-syrus[bot]@users.noreply.github.com")
    end

    it "keeps the App bot identity for system_kind-tagged Jobs even when the owner has a connected PAT" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      user = Factories.user(name: "Human Operator", email_address: "human@example.com", github_token: "ghp_test")
      installation = Factories.installation(user: user, account_login: "acme")
      repository = Factories.repository(user: user, owner: "acme", installation: installation)
      job = repository.jobs.create!(
        user: user,
        kind: "direct",
        system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
        issue_title: "Fix broken main branch",
        state: "queued"
      )

      identity = described_class.for(job)

      expect(identity.git_name).to eq("tkadauke-syrus[bot]")
      expect(identity.git_email).to eq("tkadauke-syrus[bot]@users.noreply.github.com")
    end

    it "keeps the App bot identity for infrastructure-kind Jobs even when this repository's installation is inactive" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      user = Factories.user(name: "Human Operator", email_address: "human@example.com", github_token: "ghp_test")
      installation = Factories.installation(user: user, account_login: "acme", removed_at: Time.current)
      repository = Factories.repository(user: user, owner: "acme", installation: installation)
      job = repository.jobs.create!(
        user: user,
        kind: "main_grader",
        state: "queued"
      )

      identity = described_class.for(job)

      expect(identity.git_name).to eq("tkadauke-syrus[bot]")
      expect(identity.git_email).to eq("tkadauke-syrus[bot]@users.noreply.github.com")
    end
  end

  describe "#append_co_authored_by" do
    it "appends the human co-author trailer when the App bot is the actual commit author" do
      AppSetting.current.update!(github_app_id: 123, github_app_slug: "tkadauke-syrus")
      user = Factories.user(name: "Human Operator", email_address: "human@example.com", github_token: nil)
      installation = Factories.installation(user: user, account_login: "acme")
      repository = Factories.repository(user: user, owner: "acme", installation: installation)
      job = Factories.job_record(repository: repository)
      identity = described_class.for(job)

      message = identity.append_co_authored_by("Implement the thing\n")

      expect(message).to eq("Implement the thing\n\nCo-Authored-By: Human Operator <human@example.com>")
      expect(identity.append_co_authored_by(message).scan("Co-Authored-By:").size).to eq(1)
    end

    it "omits the redundant co-author trailer once the owner is the actual commit author" do
      user = Factories.user(name: "Human Operator", email_address: "human@example.com", github_token: "ghp_test")
      job = Factories.job_record(repository: Factories.repository(user: user), kind: "direct", issue_number: nil)
      identity = described_class.for(job)

      expect(identity.append_co_authored_by("Implement the thing\n")).to eq("Implement the thing\n")
    end
  end
end
