module DeployBranchHead
  def branch_ref_url
    "https://api.github.com/repos/#{repository.slug}/git/refs/heads/#{repository.default_branch}"
  end

  def stub_head(sha)
    stub_request(:get, branch_ref_url).to_return(
      body: { object: { sha: sha } }.to_json, headers: { "Content-Type" => "application/json" }
    )
  end
end
