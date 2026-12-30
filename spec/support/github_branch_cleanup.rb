module GithubBranchCleanup
  def stub_branch_cleanup(sha:)
    stub_request(:get, %r{https://api.github.com/repos/acme/widgets/pulls(?:\?|$)})
      .to_return_json(body: [])
    stub_request(:get, branch_refs).to_return_json(body: { object: { sha: sha } })
    stub_request(:delete, branch_refs).to_return(status: 204)
  end

  def branch_refs
    %r{https://api.github.com/repos/acme/widgets/git/refs/heads/}
  end

  def branch_url(branch)
    "https://api.github.com/repos/acme/widgets/git/refs/heads/#{branch}"
  end
end
