module ClaudeProviderFixtures
  # ChatSessions::Creator always sends a first message. Replay and capture
  # need an empty conversation so they can supply the exact history.
  def empty_claude_chat(user, repository: nil)
    user.chat_sessions.create!(repository: repository, chat_provider: "claude")
  end

  def additional_claude_account(user, token)
    accounts = user.provider_accounts.where(provider_key: "claude")
    accounts.create!(
      authentication_kind: "claude_oauth_token",
      credential_payload: { "claude_oauth_token" => token },
      position: (accounts.maximum(:position) || 0) + 1
    )
  end

  # A missing file would let an unchecked lookup pass the same nil assertion.
  def with_outside_transcript(cwd)
    saved_home = ENV["HOME"]
    Dir.mktmpdir("claude-home") do |home|
      ENV["HOME"] = home
      path = ClaudeAgent::SessionPaths.canonical_path_for(home: home, cwd: cwd, session_id: "../outside")
      FileUtils.mkdir_p(File.dirname(path, 2))
      File.write(path, %({"type":"system"}\n))
      allow(File).to receive(:read).and_call_original
      expect(File).not_to receive(:read).with(%r{/outside\.jsonl\z}, any_args)
      yield home
    end
  ensure
    ENV["HOME"] = saved_home
  end
end
