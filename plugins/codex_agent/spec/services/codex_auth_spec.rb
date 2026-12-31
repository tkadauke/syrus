require "rails_helper"
require "tmpdir"

RSpec.describe CodexAuth do
  let_it_be(:auth_json) { Factories.codex_auth_json(access_token: "access-token") }
  let_it_be(:user) { Factories.user(codex_api_key: "sk-test", codex_auth_json: auth_json) }

  describe ".with_refresh_lock" do
    it "does not reload users in api_key mode" do
      stale_user = User.find(user.id)
      user.update!(name: "Updated")

      described_class.with_refresh_lock(user: stale_user) do
        expect(stale_user.name).not_to eq("Updated")
      end
    end

    it "reloads ChatGPT auth before yielding" do
      user.update!(codex_auth_mode: "chatgpt_login")
      stale_user = User.find(user.id)
      user.update!(codex_auth_json: Factories.codex_auth_json(access_token: "fresh-access-token"))

      described_class.with_refresh_lock(user: stale_user) do
        expect(stale_user.codex_auth_json).to include("fresh-access-token")
      end
    end
  end

  # Regression: the lock name spelled out a provider account's UUID (70
  # characters), MySQL rejects user-level lock names over 64, and every Codex
  # run refreshing a ChatGPT login failed before the agent started.
  describe ".refresh_lock_name" do
    it "fits MySQL's user-level lock name limit and stays distinct per account" do
      account_id = "c5495c2f-9f01-4eeb-9f6b-96cce0bcaf8d"
      account = ProviderAccount.new(public_id: account_id)
      other = ProviderAccount.new(public_id: "0a806db2-2f02-455d-9e1d-4e1fd6e1a3b2")
      long_user = User.new(id: 9_999_999_999)

      name = described_class.refresh_lock_name(long_user, account)

      expect(name.length).to be <= CodexAuth::MYSQL_LOCK_NAME_LIMIT
      expect(name).to start_with("syrus:codex_auth:")
      expect(name).not_to eq(described_class.refresh_lock_name(long_user, other))
      expect(name).not_to eq(described_class.refresh_lock_name(long_user, nil))
      expect(described_class.refresh_lock_name(long_user, account)).to eq(name)
    end

    it "takes the MySQL refresh lock under that name" do
      user.update!(codex_auth_mode: "chatgpt_login")
      account = user.default_provider_account("codex")
      allow(ActiveRecord::Base.connection).to receive(:adapter_name).and_return("Mysql2")
      statements = []
      allow(ActiveRecord::Base.connection).to receive(:select_value).and_wrap_original do |original, sql, *rest|
        next(statements << sql; 1) if sql.include?("GET_LOCK") || sql.include?("RELEASE_LOCK")

        original.call(sql, *rest)
      end

      described_class.with_refresh_lock(user: user, provider_account: account) { :ok }

      lock_sql = statements.find { |sql| sql.include?("GET_LOCK") }
      name = lock_sql[/GET_LOCK\('([^']+)'/, 1]
      expect(name).to eq(described_class.refresh_lock_name(user, account))
      expect(name.length).to be <= 64
    end

    it "declares codex_login_refresh_busy, from the lock result, when another refresh holds the lock" do
      user.update!(codex_auth_mode: "chatgpt_login")
      allow(ActiveRecord::Base.connection).to receive(:adapter_name).and_return("Mysql2")
      allow(ActiveRecord::Base.connection).to receive(:select_value).and_wrap_original do |original, sql, *rest|
        next(0) if sql.include?("GET_LOCK")

        original.call(sql, *rest)
      end

      expect { described_class.with_refresh_lock(user: user, timeout: 5) { :never } }
        .to raise_error(CodexAuth::Error) { |error|
          problem = FailureProblems.for_exception(error)
          expect(problem.code).to eq("codex_login_refresh_busy")
          expect(problem.provenance).to eq("structured")
          expect(problem.evidence).to eq(lock_wait_seconds: 5)
        }
    end
  end

  describe "#prepare!" do
    it "returns the API key and does not run login in api_key mode" do
      called = false
      auth = described_class.new(
        user: user,
        codex_home: "/tmp/codex-home",
        runner: ->(**) { called = true }
      )

      result = auth.prepare!

      expect(result.api_key).to eq("sk-test")
      expect(called).to be(false)
    end

    it "requires an API key in api_key mode" do
      user.update!(codex_api_key: nil)

      Dir.mktmpdir do |home|
        expect { described_class.new(user: user, codex_home: home).prepare! }.to raise_error(CodexAuth::Error)
        expect(File).not_to exist(File.join(home, "auth.json"))
      end
    end

    it "writes auth.json into CODEX_HOME in chatgpt_login mode" do
      user.update!(codex_auth_mode: "chatgpt_login")
      received = nil
      Dir.mktmpdir do |home|
        auth = described_class.new(
          user: user,
          codex_home: home,
          runner: ->(**kwargs) { received = kwargs }
        )

        result = auth.prepare!

        expect(result.api_key).to be_nil
        expected_json = JSON.pretty_generate(JSON.parse(auth_json)) + "\n"
        expect(received).to include(codex_home: home, auth_json: expected_json)
        expect(File.directory?(home)).to be(true)
      end
    end

    it "requires auth.json in chatgpt_login mode" do
      user.update!(codex_auth_mode: "chatgpt_login", codex_auth_json: nil)

      Dir.mktmpdir do |home|
        expect { described_class.new(user: user, codex_home: home).prepare! }.to raise_error(CodexAuth::Error)
        expect(File).not_to exist(File.join(home, "auth.json"))
      end
    end

    it "rejects invalid auth.json" do
      user.update!(codex_auth_mode: "chatgpt_login", codex_auth_json: "{")

      Dir.mktmpdir do |home|
        expect { described_class.new(user: user, codex_home: home).prepare! }.to raise_error(CodexAuth::Error)
        expect(File).not_to exist(File.join(home, "auth.json"))
      end
    end

    it "requires ChatGPT tokens in auth.json" do
      user.update!(codex_auth_mode: "chatgpt_login", codex_auth_json: Factories.codex_auth_json(id_token: nil))

      Dir.mktmpdir do |home|
        expect { described_class.new(user: user, codex_home: home).prepare! }.to raise_error(CodexAuth::Error)
        expect(File).not_to exist(File.join(home, "auth.json"))
      end
    end
  end

  describe "default runner" do
    it "writes auth.json with owner-only permissions" do
      user.update!(codex_auth_mode: "chatgpt_login")
      Dir.mktmpdir do |home|
        described_class.new(user: user, codex_home: home).prepare!

        auth_path = File.join(home, "auth.json")
        expect(JSON.parse(File.read(auth_path))["tokens"]["access_token"]).to eq("access-token")
        expect(File.stat(auth_path).mode & 0o777).to eq(0o600)
      end
    end

    it "does not rewrite auth.json when the normalized contents are unchanged" do
      user.update!(codex_auth_mode: "chatgpt_login")
      Dir.mktmpdir do |home|
        described_class.new(user: user, codex_home: home).prepare!
        auth_path = File.join(home, "auth.json")

        File.utime(0, 0, auth_path)

        expect { described_class.new(user: user, codex_home: home).prepare! }
          .not_to change { File.mtime(auth_path) }
      end
    end

    it "persists refreshed auth.json from CODEX_HOME back to the user" do
      user.update!(codex_auth_mode: "chatgpt_login")
      refreshed = Factories.codex_auth_json(access_token: "new-access-token")

      Dir.mktmpdir do |home|
        File.write(File.join(home, "auth.json"), refreshed)
        described_class.new(user: user, codex_home: home).persist_updated_auth_json

        expect(user.reload.codex_auth_json).to eq(JSON.pretty_generate(JSON.parse(refreshed)) + "\n")
      end
    end

    it "does not overwrite newer stored ChatGPT auth from an older invocation" do
      user.update!(codex_auth_mode: "chatgpt_login",
                   codex_auth_json: Factories.codex_auth_json(access_token: "old-access-token"))
      newer = JSON.pretty_generate(JSON.parse(Factories.codex_auth_json(access_token: "newer-access-token"))) + "\n"

      Dir.mktmpdir do |home|
        auth = described_class.new(user: user, codex_home: home)
        auth.prepare!

        user.update!(codex_auth_json: newer)
        File.write(File.join(home, "auth.json"),
                   Factories.codex_auth_json(access_token: "stale-refresh-token"))

        auth.persist_updated_auth_json

        expect(user.reload.codex_auth_json).to eq(newer)
      end
    end
  end
  describe CodexAuth::Modes do
    it "resolves each known mode to an object" do
      expect(described_class.for("api_key").refreshes_login?).to be(false)
      expect(described_class.for("chatgpt_login").refreshes_login?).to be(true)
    end

    it "rejects unknown modes" do
      expect { described_class.for("bogus") }.to raise_error(CodexAuth::Error)
    end
  end
end
